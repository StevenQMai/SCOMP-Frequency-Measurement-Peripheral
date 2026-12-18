library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ADC_Peripheral is
    port(
        clk      : in std_logic;
        resetn   : in std_logic;
        IO_ADDR  : in std_logic_vector(10 downto 0);
        IO_READ  : in std_logic;
        IO_WRITE : in std_logic;
        IO_DATA  : inout std_logic_vector(15 downto 0);
        ADC_SCLK : out std_logic;
        ADC_CONV : out std_logic;
        ADC_SDI  : out std_logic;
        ADC_SDO  : in std_logic
    );
end ADC_Peripheral;

architecture a of ADC_Peripheral is
     -- memory-mapped register addresses for cpu bus access
    constant DATA_ADDR       : std_logic_vector(10 downto 0) := "00011000000";
    constant CONTROL_ADDR    : std_logic_vector(10 downto 0) := "00011000001";
    constant STATUS_ADDR     : std_logic_vector(10 downto 0) := "00011000010";

    constant CLOCK_FREQUENCY : integer := 10000000;
    constant MIN_AMP : integer := 400; -- threshold for detection
    constant WARMUP_CYCLES   : integer := 3; -- min frequency cycles ignored after signal detection to allow moving average to stabilize

    signal reading_data    : std_logic;
    signal writing_control : std_logic;
    signal reading_status  : std_logic;

    type buffer_type is array (0 to 1023) of std_logic_vector(11 downto 0);
    signal adc_buffer : buffer_type;

    signal buffer_index : unsigned(9 downto 0); -- tracks current write position, 1024-word RAM
    signal buffer_ready : std_logic;

    signal tick_counter : unsigned(15 downto 0);
    signal take_sample  : std_logic;

    signal adc_channel : std_logic_vector(2 downto 0);

    type main_state_type is (IDLE, START_CONV, WAIT_CONV, STORE_SAMPLE);
    signal main_state : main_state_type;

    signal sample_valid   : std_logic;
    signal current_sample : unsigned(11 downto 0);

    signal data_out    : std_logic_vector(15 downto 0);
    signal drive_bus   : std_logic;
    signal status_out  : std_logic_vector(15 downto 0);

    signal freq_result : std_logic_vector(15 downto 0);

    -- min/max tracked over the current window; holds the previous window's values
    signal running_min    : unsigned(11 downto 0);
    signal running_max    : unsigned(11 downto 0);
    signal saved_min      : unsigned(11 downto 0);
    signal saved_max      : unsigned(11 downto 0);
    signal crossing_level : unsigned(11 downto 0);
    signal signal_amp     : unsigned(11 downto 0);

    signal was_above : std_logic;

    signal cycle_counter : unsigned(31 downto 0);
    signal last_measured : unsigned(31 downto 0);
    signal avg_measured  : unsigned(31 downto 0);

    -- ring buffer storing the last 4 measured periods for moving average
    type period_buf_type is array (0 to 3) of unsigned(31 downto 0);
    signal period_buf : period_buf_type;

    signal warmup_count : integer range 0 to WARMUP_CYCLES;

    type spi_state_type is (SPI_IDLE, SPI_CONV_PULSE, SPI_CONV_WAIT, SPI_TRANSFER, SPI_HOLD);
    signal spi_state : spi_state_type;

    signal spi_start        : std_logic;
    signal spi_busy         : std_logic;
    signal spi_data_in      : std_logic_vector(11 downto 0);

    signal spi_clk_div      : integer range 0 to 1;
    signal spi_clk_internal : std_logic;
    signal spi_rising       : std_logic;
    signal spi_falling      : std_logic;

    signal bits_left   : integer range 0 to 12; -- remaining SPI bits during transfer
    signal wait_count  : integer range 0 to 200; -- manage hardware delays for ADC conversion / timing synchronization

    signal spi_command  : std_logic_vector(11 downto 0);
    signal tx_shift_reg : std_logic_vector(11 downto 0); -- tx = transmitting to adc
    signal rx_shift_reg : std_logic_vector(11 downto 0); -- rx = receiving from adc

begin

-- map selected channel to 12-bit SPI word format for ADC hardware
    process(adc_channel)
    begin
        spi_command(11) <= '1';
        spi_command(10) <= adc_channel(0);
        spi_command(9)  <= adc_channel(2);
        spi_command(8)  <= adc_channel(1);
        spi_command(7)  <= '1';
        spi_command(6)  <= '0';
        spi_command(5)  <= '0';
        spi_command(4)  <= '0';
        spi_command(3)  <= '0';
        spi_command(2)  <= '0';
        spi_command(1)  <= '0';
        spi_command(0)  <= '0';
    end process;

    ADC_SCLK <= spi_clk_internal;

    process(IO_ADDR, IO_READ, IO_WRITE)
    begin
        reading_data    <= '0';
        writing_control <= '0';
        reading_status  <= '0';

        if IO_ADDR = DATA_ADDR and IO_READ = '1' then
            reading_data <= '1';
        end if;

        if IO_ADDR = CONTROL_ADDR and IO_WRITE = '1' then
            writing_control <= '1';
        end if;

        if IO_ADDR = STATUS_ADDR and IO_READ = '1' then
            reading_status <= '1';
        end if;
    end process;

    status_out(0) <= buffer_ready;
    status_out(15 downto 1) <= (others => '0');

    drive_bus <= reading_data or reading_status;

    -- select which register value to present on the bus depending on address
    process(reading_data, reading_status, freq_result, status_out)
    begin
        if reading_data = '1' then
            data_out <= freq_result;
        elsif reading_status = '1' then
            data_out <= status_out;
        else
            data_out <= (others => '0');
        end if;
    end process;

    -- prevent bus conflict by only driving IO_DATA during active read cycles
    process(drive_bus, data_out)
    begin
        if drive_bus = '1' then
            IO_DATA <= data_out;
        else
            IO_DATA <= (others => 'Z');
        end if;
    end process;

    -- latch the channel selection bits written by the cpu
    process(clk, resetn)
    begin
        if resetn = '0' then
            adc_channel <= "000";
        elsif rising_edge(clk) then
            if writing_control = '1' then
                adc_channel <= IO_DATA(4 downto 2);
            end if;
        end if;
    end process;

    -- sample rate divider: fires take_sample once per conversion period
    process(clk, resetn)
    begin
        if resetn = '0' then
            tick_counter <= (others => '0');
            take_sample  <= '0';
        elsif rising_edge(clk) then
            take_sample <= '0';
	-- triggers new conversion roughly every 1525 clock cycles (10,000,000Hz / 1525 ~= 6.56 kHz sampling rate)
            if tick_counter = 1524 then
                tick_counter <= (others => '0');
                take_sample  <= '1';
            else
                tick_counter <= tick_counter + 1;
            end if;
        end if;
    end process;

    process(clk, resetn)
    begin
        if resetn = '0' then
            spi_state  <= SPI_IDLE;
            bits_left  <= 0;
            wait_count <= 0;
            ADC_CONV   <= '0';
            spi_busy   <= '0';
        elsif rising_edge(clk) then
            case spi_state is
                when SPI_IDLE =>
                    ADC_CONV <= '0';
                    spi_busy <= '0';
                    if spi_start = '1' then
                        spi_state  <= SPI_CONV_PULSE;
                        ADC_CONV   <= '1';
                        spi_busy   <= '1';
                        wait_count <= 3;
                    end if;

                when SPI_CONV_PULSE =>
                    if wait_count = 0 then
                        ADC_CONV   <= '0';
                        wait_count <= 80;
                        spi_state  <= SPI_CONV_WAIT;
                    else
                        ADC_CONV   <= '1';
                        wait_count <= wait_count - 1;
                    end if;

                when SPI_CONV_WAIT =>
                    if wait_count = 0 then
                        spi_state <= SPI_TRANSFER;
                        bits_left <= 11;
                    else
                        wait_count <= wait_count - 1;
                    end if;

                when SPI_TRANSFER =>
                    if spi_rising = '1' then
                        if bits_left /= 0 then
                            bits_left <= bits_left - 1;
                        else
                            spi_state <= SPI_HOLD;
                        end if;
                    end if;

                when SPI_HOLD =>
                    ADC_CONV <= '0';
                    spi_busy <= '0';
                    if spi_start = '0' then
                        spi_state <= SPI_IDLE;
                    end if;
            end case;
        end if;
    end process;

    process(clk, resetn)
    begin
        if resetn = '0' then
            spi_clk_div      <= 0;
            spi_clk_internal <= '0';
            spi_rising       <= '0';
            spi_falling      <= '0';
        elsif rising_edge(clk) then
            spi_rising  <= '0';
            spi_falling <= '0';
            if spi_state = SPI_TRANSFER then
                spi_clk_div <= spi_clk_div + 1;
                if spi_clk_div = 0 then
                    spi_clk_div      <= 0;
                    spi_clk_internal <= not spi_clk_internal;
                    if spi_clk_internal = '0' then
                        spi_rising <= '1';
                    else
                        spi_falling <= '1';
                    end if;
                end if;
            else
                spi_clk_div      <= 0;
                spi_clk_internal <= '0';
            end if;
        end if;
    end process;

    process(clk, resetn)
    begin
        if resetn = '0' then
            tx_shift_reg <= (others => '0');
            rx_shift_reg <= (others => '0');
            spi_data_in  <= (others => '0');
            ADC_SDI      <= '0';
        elsif rising_edge(clk) then
            if spi_state = SPI_IDLE then
                if spi_start = '1' then
                    tx_shift_reg <= spi_command;
                    ADC_SDI      <= spi_command(11);
                end if;
            elsif spi_state = SPI_TRANSFER then
                if spi_rising = '1' then
                    rx_shift_reg <= rx_shift_reg(10 downto 0) & ADC_SDO;
                    if bits_left = 0 then
                        spi_data_in <= rx_shift_reg(10 downto 0) & ADC_SDO;
                    end if;
                end if;
                if spi_falling = '1' then
                    tx_shift_reg <= tx_shift_reg(10 downto 0) & '0';
                    ADC_SDI      <= tx_shift_reg(10);
                end if;
            end if;
        end if;
    end process;

    process(clk, resetn)
    begin
        if resetn = '0' then
            main_state     <= IDLE;
            spi_start      <= '0';
            buffer_index   <= (others => '0');
            buffer_ready   <= '0';
            sample_valid   <= '0';
            current_sample <= (others => '0');
        elsif rising_edge(clk) then
            sample_valid <= '0';

            case main_state is
                when IDLE =>
                    spi_start <= '0';
                    if take_sample = '1' then
                        main_state <= START_CONV;
                    end if;

                when START_CONV =>
                    spi_start <= '1';
                    if spi_busy = '1' then
                        spi_start  <= '0';
                        main_state <= WAIT_CONV;
                    end if;

                when WAIT_CONV =>
                    spi_start <= '0';
                    if spi_busy = '0' then
                        main_state <= STORE_SAMPLE;
                    end if;

                when STORE_SAMPLE =>
                    adc_buffer(to_integer(buffer_index)) <= spi_data_in;
                    current_sample <= unsigned(spi_data_in);
                    sample_valid   <= '1';
                    if buffer_index = 1023 then
                        buffer_index <= (others => '0');
                        buffer_ready <= '1';
                    else
                        buffer_index <= buffer_index + 1;
                    end if;
                    main_state <= IDLE;
            end case;
        end if;
    end process;


-- block statistics every 1024 samples to stabilize the next window's threshold
    process(clk, resetn)
    begin
        if resetn = '0' then
            running_min <= (others => '1');
            running_max <= (others => '0');
            saved_min   <= (others => '1');
            saved_max   <= (others => '0');
        elsif rising_edge(clk) then
            if sample_valid = '1' then
                if buffer_index = 0 then
                    saved_min   <= running_min;
                    saved_max   <= running_max;
                    running_min <= current_sample;
                    running_max <= current_sample;
                else
                    if current_sample < running_min then
                        running_min <= current_sample;
                    end if;
                    if current_sample > running_max then
                        running_max <= current_sample;
                    end if;
                end if;
            end if;
        end if;
    end process;

-- calculate the signal midpoint to identify period boundaries regardless of DC offset
    process(saved_max, saved_min)
        variable temp_sum : unsigned(15 downto 0);
    begin
        temp_sum := resize(saved_max, 16) + resize(saved_min, 16);
        crossing_level <= resize(temp_sum / 2, 12);
    end process;

    process(saved_max, saved_min)
    begin
        if saved_max >= saved_min then
            signal_amp <= saved_max - saved_min;
        else
            signal_amp <= (others => '0');
        end if;
    end process;

-- zero crossing detector, measures periods between rising crossings and computes frequency    
process(clk, resetn)
        variable above_now  : std_logic;
        variable period_sum : unsigned(31 downto 0);
        variable avg_val    : unsigned(31 downto 0);
    begin
        if resetn = '0' then
            was_above     <= '0';
            cycle_counter <= (others => '0');
            last_measured <= (others => '0');
            avg_measured  <= (others => '0');
            warmup_count  <= 0;
            freq_result   <= (others => '0');
            for i in 0 to 3 loop
                period_buf(i) <= (others => '0');
            end loop;
        elsif rising_edge(clk) then
            cycle_counter <= cycle_counter + 1;

            if sample_valid = '1' then
                if current_sample >= crossing_level then
                    above_now := '1';
                else
                    above_now := '0';
                end if;

                was_above <= above_now;

                if was_above = '0' and above_now = '1' then
                    last_measured <= cycle_counter;
                    cycle_counter <= (others => '0');

                    period_buf(0) <= cycle_counter;
                    period_buf(1) <= period_buf(0);
                    period_buf(2) <= period_buf(1);
                    period_buf(3) <= period_buf(2);

                    if warmup_count < WARMUP_CYCLES then
                        warmup_count <= warmup_count + 1;
                        freq_result  <= (others => '0');
                    else
		-- average the last 4 cycles for a moving average
                        period_sum := cycle_counter + period_buf(0)
                                    + period_buf(1) + period_buf(2);
                        avg_val := period_sum / 4;
                        avg_measured <= avg_val;

                        if avg_val = 0 then
                            freq_result <= (others => '0');
                        else
                            freq_result <= std_logic_vector(
                                resize(to_unsigned(CLOCK_FREQUENCY, 32) / avg_val, 16));
                        end if;
                    end if;
                end if;
            end if;

	-- if signal falls below amplitude threshold suppress output and reset warmup
            if signal_amp < to_unsigned(MIN_AMP, 12) then
                freq_result  <= (others => '0');
                warmup_count <= 0;
            end if;
        end if;
    end process;

end a;
