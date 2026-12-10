//============================================================================
// Atari TT030 para Poseidon (placa estilo MiST)
//
// Envoltorio de falcon_system con TT = 1 (Falcon_MiSTer de apolkosnik, rama
// main, proyecto TT030.qpf: FALCON_TT, sin DSP ni IDE) con los modulos de
// MiST: user_io, data_io y mist_video. Es el falcon_mist_top del Falcon con
// lo que cambia el TT:
//
//   - Memoria: la DDR3 de MiSTer pasa a los 32 MB de la SDRAM
//     (falcon_sdram, ADDR_BITS 22): 16 MB para el espacio de 24 bits
//     (ST-RAM hasta 10 MB, TOS, cartucho) y 16 MB de TT-RAM en $01000000.
//   - Discos: 4 imagenes (Floppy A, Floppy B o CD-ROM, SCSI 0, SCSI 1) por
//     falcon_sd_bridge (TT = 1).
//   - FPU 68882 en la FPGA (rtl/fpu), por el buzon, como en el Falcon.
//   - Monitor VGA en color: modos ST y TT baja/media a 31 kHz. TT alta
//     (1280x960, monitor ECL) no: en MiSTer la saca el escalador.
//   - Sin tarjeta VME (va por el framebuffer del escalador de MiSTer), sin
//     DaynaPORT (lo atiende un programa del ARM), sin puertos serie ni MIDI.
//   - Sin persistencia de NVRAM (en MiSTer depende del Main modificado).
//
// Port de Shaeon (Carlos Palmero).
//============================================================================

module tt030_mist_top
(
	input         CLOCK_50,

	output        LED,

	output  [5:0] VGA_R,
	output  [5:0] VGA_G,
	output  [5:0] VGA_B,
	output        VGA_HS,
	output        VGA_VS,

	input         SPI_SCK,
	inout         SPI_DO,
	input         SPI_DI,
	input         SPI_SS2,
	input         SPI_SS3,
	input         CONF_DATA0,

	output        I2S_BCK,
	output        I2S_LRCK,
	output        I2S_DATA,

	output [12:0] SDRAM_A,
	inout  [15:0] SDRAM_DQ,
	output        SDRAM_DQML,
	output        SDRAM_DQMH,
	output        SDRAM_nWE,
	output        SDRAM_nCAS,
	output        SDRAM_nRAS,
	output        SDRAM_nCS,
	output  [1:0] SDRAM_BA,
	output        SDRAM_CLK,
	output        SDRAM_CKE
);

`include "build_id.v"

`ifdef BIG_OSD
localparam bit BIG_OSD = 1;
`else
localparam bit BIG_OSD = 0;
`endif

// Indices de data_io: 0 = TT030.ROM, que el firmware carga solo al
// arrancar; 1 = "Load TOS"; 2 = cartucho. Imagenes: S0..S3; en S1 va el
// disquete B (.ST) o el CD-ROM (.ISO), segun el tamano (falcon_sd_bridge).
//   status[3]   ST-RAM: 10 MB, 4 MB
//   status[12]  TT-RAM: 16 MB, ninguna (se toma en el reset en frio)
//   status[13]  borde de los modos ST: recortado a 640 puntos, completo (672)
localparam CONF_STR = {
	"TT030;;",
	"F,IMGROM,Load TOS;",
	"F,STCIMGROM,Load Cartridge;",
	"S0U,ST ,Floppy A:;",
	"S1U,ST ISO,Floppy B / CD:;",
	"S2U,VHDIMGHDF,SCSI 0;",
	"S3U,VHDIMGHDF,SCSI 1;",
	"O3,ST-RAM,10 MB,4 MB;",
	"OC,TT-RAM,16 MB,None;",
	"OD,ST border,640,Full;",
	"T0,Reset;",
	"T7,Cold Reset;",
	"V,v",`BUILD_DATE
};

/////////////////  RELOJES  ////////////////////////
wire clk_sys;      // 32,03 MHz: CPU y chipset
wire clk_mem;      // 96,09 MHz: SDRAM (SDRAM_CLK es este reloj invertido)
wire clk_rd;       // 96,09 MHz retrasado: captura de las lecturas de la SDRAM
wire clk_pix;      // 25,205 MHz: pixel de los modos VGA (falcon_vga_resync),
                   // 48/61 de clk_sys, del mismo VCO
wire pll_locked;

pll pll
(
	.inclk0(CLOCK_50),
	.c0(clk_sys),
	.c1(clk_mem),
	.c2(clk_rd),
	.c3(clk_pix),
	.locked(pll_locked)
);

// SDRAM_CLK es clk_mem invertido, sacado por un registro DDR del propio pin
// (el nivel alto del reloj pone un 0 en la pata y el bajo un 1): sale por el
// mismo tipo de registro que las ordenes y los datos, con los retardos
// emparejados, y la SDRAM las ve a mitad de ciclo.
altddio_out #(
	.extend_oe_disable("OFF"),
	.intended_device_family("Cyclone IV GX"),
	.invert_output("OFF"),
	.lpm_hint("UNUSED"),
	.lpm_type("altddio_out"),
	.oe_reg("UNREGISTERED"),
	.power_up_high("OFF"),
	.width(1)
) sdramclk_ddr (
	.datain_h(1'b0),
	.datain_l(1'b1),
	.outclock(clk_mem),
	.dataout(SDRAM_CLK),
	.aclr(1'b0),
	.aset(1'b0),
	.oe(1'b1),
	.outclocken(1'b1),
	.sclr(1'b0),
	.sset(1'b0)
);

/////////////////  USER_IO / DATA_IO  //////////////
wire [63:0] status;
wire  [1:0] buttons;
wire        scandoubler_disable, no_csync, ypbpr;
wire [31:0] joystick_0, joystick_1;
wire [63:0] rtc_mist;

wire        key_pressed, key_extended, key_strobe;
wire  [7:0] key_code;
wire  [8:0] mouse_x, mouse_y;
wire  [7:0] mouse_flags;
wire        mouse_strobe;

wire [31:0] m_lba;
wire  [3:0] m_rd, m_wr;
wire        m_ack;
wire  [8:0] m_buff_addr;
wire  [7:0] m_dout, m_din;
wire        m_dout_strobe;
wire  [3:0] m_img_mounted;
wire [63:0] img_size;

user_io #(
	.STRLEN($size(CONF_STR)>>3),
	.SD_IMAGES(4),
	.FEATURES(32'h0 | (BIG_OSD << 13))
) user_io (
	.clk_sys(clk_sys),
	.clk_sd(clk_sys),
	.SPI_SS_IO(CONF_DATA0),
	.SPI_CLK(SPI_SCK),
	.SPI_MOSI(SPI_DI),
	.SPI_MISO(SPI_DO),
	.conf_str(CONF_STR),
	.status(status),
	.buttons(buttons),
	.scandoubler_disable(scandoubler_disable),
	.ypbpr(ypbpr),
	.no_csync(no_csync),
	.joystick_0(joystick_0),
	.joystick_1(joystick_1),
	.rtc(rtc_mist),
	.key_strobe(key_strobe),
	.key_pressed(key_pressed),
	.key_extended(key_extended),
	.key_code(key_code),
	.mouse_x(mouse_x),
	.mouse_y(mouse_y),
	.mouse_flags(mouse_flags),
	.mouse_strobe(mouse_strobe),
	.ps2_kbd_clk_i(1'b1),
	.ps2_kbd_data_i(1'b1),
	.ps2_mouse_clk_i(1'b1),
	.ps2_mouse_data_i(1'b1),
	.sd_lba(m_lba),
	.sd_rd(m_rd),
	.sd_wr(m_wr),
	.sd_ack(m_ack),
	.sd_ack_conf(),
	.sd_ack_x(),
	.sd_conf(1'b0),
	.sd_sdhc(1'b1),
	.sd_dout(m_dout),
	.sd_dout_strobe(m_dout_strobe),
	.sd_din(m_din),
	.sd_din_strobe(),
	.sd_buff_addr(m_buff_addr),
	.img_mounted(m_img_mounted),
	.img_size(img_size)
);

wire        ioctl_download;
wire  [7:0] ioctl_index;
wire        ioctl_wr;
wire [26:0] ioctl_addr;
wire  [7:0] ioctl_dout;

data_io data_io (
	.clk_sys(clk_sys),
	.SPI_SCK(SPI_SCK),
	.SPI_SS2(SPI_SS2),
	.SPI_SS4(1'b1),
	.SPI_DI(SPI_DI),
	.SPI_DO(SPI_DO),
	.clkref_n(1'b0),
	.ioctl_download(ioctl_download),
	.ioctl_index(ioctl_index),
	.ioctl_wr(ioctl_wr),
	.ioctl_addr(ioctl_addr),
	.ioctl_dout(ioctl_dout)
);

/////////////////  ENTRADAS AL FORMATO DE MISTER  ////
// ps2_key: {cambia, pulsada, extendida, codigo}
reg [10:0] ps2_key = 11'd0;
always @(posedge clk_sys)
	if (key_strobe) ps2_key <= {~ps2_key[10], key_pressed, key_extended, key_code};

// ps2_mouse: {cambia, dy, dx, flags}, los mismos bytes del PS/2
reg [24:0] ps2_mouse = 25'd0;
always @(posedge clk_sys)
	if (mouse_strobe) ps2_mouse <= {~ps2_mouse[24], mouse_y[7:0], mouse_x[7:0], mouse_flags};

// RTC: MiST da los mismos 64 bits (BCD) que MiSTer; el bit 64 cambia con
// cada dato nuevo
reg [64:0] rtc = 65'd0;
always @(posedge clk_sys)
	if (rtc_mist != rtc[63:0]) rtc <= {~rtc[64], rtc_mist};

/////////////////  RESET Y CARGA DE ROM  ////////////
// Igual que Falcon.sv: TOS en $E00000 (indices 0 y 1), cartucho en $FA0000
wire rom_download  = ioctl_download && (ioctl_index[5:0] <= 6'd1);
wire cart_download = ioctl_download && (ioctl_index[5:0] == 6'd2);
reg  rom_loaded = 0;
always @(posedge clk_sys) if (rom_download) rom_loaded <= 1;

// FIFO entre data_io y el cargador: data_io no espera (en MiSTer el
// cargador frena a hps_io con ioctl_wait), y una escritura en la SDRAM
// puede coincidir con una rafaga de video y un refresco
reg  [31:0] ld_fifo [0:15];       // {direccion, dato}
reg   [3:0] ld_wp = 4'd0, ld_rp = 4'd0;
wire        ld_empty = (ld_wp == ld_rp);
wire        ld_busy;
reg         ld_wr = 1'b0;
reg  [23:0] ld_addr;
reg   [7:0] ld_data;
wire [23:0] ld_in_addr = rom_download ? {5'b11100, ioctl_addr[18:0]} : {7'b1111101, ioctl_addr[16:0]};

always @(posedge clk_sys) begin
	ld_wr <= 1'b0;
	if (ioctl_wr && (rom_download || cart_download)) begin
		ld_fifo[ld_wp] <= {ld_in_addr, ioctl_dout};
		ld_wp <= ld_wp + 4'd1;
	end
	// falcon_memarb guarda el byte en ld_wr y baja ld_busy al tomarlo
	if (!ld_empty && !ld_busy && !ld_wr) begin
		{ld_addr, ld_data} <= ld_fifo[ld_rp];
		ld_rp <= ld_rp + 4'd1;
		ld_wr <= 1'b1;
	end
end
wire ld_pending = !ld_empty || ld_wr || ld_busy;

// La TOS en RAM (TOS 4.92) empieza con move #$2700,sr
reg [31:0] rom_head = 0;
always @(posedge clk_sys)
	if (rom_download && ioctl_wr && ioctl_addr < 27'd4)
		rom_head <= {rom_head[23:0], ioctl_dout};
wire ram_tos = (rom_head == 32'h46FC2700);

reg [7:0] por_cnt = 0;
wire      por = ~&por_cnt;
always @(posedge clk_sys) if (por && pll_locked) por_cnt <= por_cnt + 1'd1;

wire cold_reset = por | status[7] | rom_download;

// La TT-RAM cambia solo en un reset en frio: 1 = 16 MB (build_tt.tcl), 0 = ninguna
reg [1:0] ttram_sel = 2'd0;
always @(posedge clk_sys) if (cold_reset) ttram_sel <= status[12] ? 2'd0 : 2'd1;

// Como en Falcon.sv (FALCON_TT): la TOS 3.06 no arranca bien si la FPU aparece
// tarde, asi que tras el encendido la maquina espera a que el buzon conteste
// (aqui lo hace falcon_fpu_mbox enseguida), 4 s como mucho
wire fpu_ok;
reg [27:0] fpu_wait = 28'd0;
always @(posedge clk_sys) if (!fpu_wait[27]) fpu_wait <= fpu_ok ? 28'h8000000 : fpu_wait + 28'd1;
wire fpu_hold = ~fpu_wait[27];

wire reset      = cold_reset | status[0] | buttons[1] |
                  rom_download | cart_download | ld_pending | ~rom_loaded | fpu_hold;

/////////////////  TT030  /////////////////////////
wire  [7:0] r, g, b;
wire        hs, vs, hblank, vblank, ce_pix;
wire signed [15:0] audio_l, audio_r;
wire        fdd_led, hdd_led;

wire  [6:0] img_mounted;
wire [63:0] c_img_size;
wire [31:0] sd_lba [7];
wire  [6:0] sd_rd, sd_wr, sd_ack;
wire  [5:0] sd_blk_cnt [7];
wire [13:0] sd_buff_addr;
wire  [7:0] sd_buff_dout;
wire  [7:0] sd_buff_din [7];
wire        sd_buff_wr;

wire        DDRAM_BUSY, DDRAM_DOUT_READY, DDRAM_RD, DDRAM_WE;
wire  [7:0] DDRAM_BURSTCNT, DDRAM_BE;
wire [28:0] DDRAM_ADDR;
wire [63:0] DDRAM_DOUT, DDRAM_DIN;

// monitor: VGA en color (el GPIP7 del TT dice "color"); el ECL de TT alta no
wire [1:0] monitor = 2'b10;

falcon_system #(.CLK_HZ(32000000), .TT(1)) system
(
	.clk(clk_sys),
	.clk_cpu(clk_sys),                 // solo lo usa el 68060
	.reset(reset),
	.cold_reset(cold_reset),
	.fpu_ok(fpu_ok),
	.por(por),

	.ram_mb(status[3] ? 4'd4 : 4'd10), // un TT tiene 10 MB de ST-RAM como mucho
	.ram_tos(ram_tos),
	.fast_ram(2'd0),
	.monitor(monitor),
	.cpu_turbo(1'b1),                  // el TT va siempre a 32 MHz
	.tt_mode(1'b1),
	.ttram_sel(ttram_sel),
	.tstat_en(1'b0),
	.net_on(1'b0),
	.vme_sel(3'd0),

	.ld_wr(ld_wr),
	.ld_addr(ld_addr),
	.ld_data(ld_data),
	.ld_busy(ld_busy),

	.ps2_key(ps2_key),
	.ps2_mouse(ps2_mouse),
	.joy0(joystick_0),
	.joy1(joystick_1),
	.ana0(16'd0),
	.ana1(16'd0),
	.rtc(rtc),
	.nv_init(1'b0), .nv_ready(), .nv_addr(6'd0),
	.nv_dout(), .nv_din(8'd0), .nv_wr(1'b0), .nv_changed(),

	.img_mounted(img_mounted),
	.img_readonly(1'b0),
	.img_size(c_img_size),
	.sd_lba(sd_lba),
	.sd_rd(sd_rd),
	.sd_wr(sd_wr),
	.sd_ack(sd_ack),
	.sd_buff_addr(sd_buff_addr),
	.sd_blk_cnt(sd_blk_cnt),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din(sd_buff_din),
	.sd_buff_wr(sd_buff_wr),

	.r(r), .g(g), .b(b),
	.hsync(hs), .vsync(vs), .hblank(hblank), .vblank(vblank), .ce_pix(ce_pix),

	.fb_en(), .fb_format(), .fb_width(), .fb_height(), .fb_base(), .fb_stride(),
	.fb_pal_wr(), .fb_pal_addr(), .fb_pal_rgb(),

	.mic_l(16'sd0),
	.mic_r(16'sd0),
	.audio_l(audio_l),
	.audio_r(audio_r),

	.midi_rx(1'b1),
	.midi_tx(),
	.ser_rx(1'b1),
	.ser_tx(),
	.ser_hs(1'b0),
	.ser_port(1'b0),
	.ser_cts(1'b0),
	.ser_rts(),

	.fdd_led(fdd_led),
	.hdd_led(hdd_led),

	.DDRAM_BUSY(DDRAM_BUSY),
	.DDRAM_BURSTCNT(DDRAM_BURSTCNT),
	.DDRAM_ADDR(DDRAM_ADDR),
	.DDRAM_DOUT(DDRAM_DOUT),
	.DDRAM_DOUT_READY(DDRAM_DOUT_READY),
	.DDRAM_RD(DDRAM_RD),
	.DDRAM_DIN(DDRAM_DIN),
	.DDRAM_BE(DDRAM_BE),
	.DDRAM_WE(DDRAM_WE)
);

falcon_sd_bridge #(.TT(1)) sd_bridge
(
	.clk(clk_sys),
	.reset(por),
	.c_lba(sd_lba),
	.c_rd(sd_rd),
	.c_wr(sd_wr),
	.c_blk_cnt(sd_blk_cnt),
	.c_ack(sd_ack),
	.c_buff_addr(sd_buff_addr),
	.c_buff_dout(sd_buff_dout),
	.c_buff_wr(sd_buff_wr),
	.c_buff_din(sd_buff_din),
	.c_img_mounted(img_mounted),
	.c_img_size(c_img_size),
	.m_lba(m_lba),
	.m_rd(m_rd),
	.m_wr(m_wr),
	.m_ack(m_ack),
	.m_buff_addr(m_buff_addr),
	.m_dout(m_dout),
	.m_dout_strobe(m_dout_strobe),
	.m_din(m_din),
	.m_img_mounted(m_img_mounted),
	.m_img_size(img_size)
);

/////////////////  FPU  ///////////////////////////
// Entre el core y la SDRAM: el buzon del 68882 ($E90000) lo atiende la FPU
wire        S_BUSY, S_DOUT_READY, S_RD, S_WE;
wire  [7:0] S_BURSTCNT, S_BE;
wire [28:0] S_ADDR;
wire [63:0] S_DOUT, S_DIN;

falcon_fpu_mbox #(.CLK_HZ(32000000)) fpu_mbox
(
	.clk(clk_sys),
	.reset(por),
	.c_BUSY(DDRAM_BUSY), .c_BURSTCNT(DDRAM_BURSTCNT), .c_ADDR(DDRAM_ADDR),
	.c_DOUT(DDRAM_DOUT), .c_DOUT_READY(DDRAM_DOUT_READY), .c_RD(DDRAM_RD),
	.c_DIN(DDRAM_DIN), .c_BE(DDRAM_BE), .c_WE(DDRAM_WE),
	.s_BUSY(S_BUSY), .s_BURSTCNT(S_BURSTCNT), .s_ADDR(S_ADDR),
	.s_DOUT(S_DOUT), .s_DOUT_READY(S_DOUT_READY), .s_RD(S_RD),
	.s_DIN(S_DIN), .s_BE(S_BE), .s_WE(S_WE)
);

/////////////////  SDRAM  /////////////////////////
falcon_sdram #(.ADDR_BITS(22)) sdram
(
	.clk(clk_sys),
	.clk_mem(clk_mem),
	.clk_rd(clk_rd),
	.init(~pll_locked),

	.DDRAM_BUSY(S_BUSY),
	.DDRAM_BURSTCNT(S_BURSTCNT),
	.DDRAM_ADDR(S_ADDR),
	.DDRAM_DOUT(S_DOUT),
	.DDRAM_DOUT_READY(S_DOUT_READY),
	.DDRAM_RD(S_RD),
	.DDRAM_DIN(S_DIN),
	.DDRAM_BE(S_BE),
	.DDRAM_WE(S_WE),

	.SDRAM_A(SDRAM_A),
	.SDRAM_DQ(SDRAM_DQ),
	.SDRAM_DQML(SDRAM_DQML),
	.SDRAM_DQMH(SDRAM_DQMH),
	.SDRAM_nWE(SDRAM_nWE),
	.SDRAM_nCAS(SDRAM_nCAS),
	.SDRAM_nRAS(SDRAM_nRAS),
	.SDRAM_nCS(SDRAM_nCS),
	.SDRAM_BA(SDRAM_BA),
	.SDRAM_CKE(SDRAM_CKE)
);

/////////////////  VIDEO  /////////////////////////
// Mientras la maquina esta en reset (sin TOS cargada, o cargandola) el
// Videl no da sincronismos, y en MiST el OSD se pinta sobre el video del
// core: sin sincronismos no hay OSD y no se puede cargar la TOS. En MiSTer
// no pasa porque el OSD lo pinta el escalador. Mientras tanto sale una
// imagen negra de 31,25 kHz / 59,5 Hz (32 MHz / 1024 / 525) con su OSD.
reg  [9:0] fb_h = 10'd0, fb_v = 10'd0;
reg        fb_hs = 1'b1, fb_vs = 1'b1, fb_hb = 1'b1, fb_vb = 1'b1;
always @(posedge clk_sys) begin
	fb_h <= fb_h + 10'd1;
	if (&fb_h) fb_v <= (fb_v == 10'd524) ? 10'd0 : fb_v + 10'd1;
	fb_hb <= (fb_h >= 10'd800);
	fb_hs <= ~(fb_h >= 10'd832 && fb_h < 10'd928);
	fb_vb <= (fb_v >= 10'd480);
	fb_vs <= ~(fb_v >= 10'd490 && fb_v < 10'd492);
end

reg fb = 1'b1;
always @(posedge clk_sys) fb <= reset;

wire [5:0] v_r  = fb ? 6'd0 : r[7:2];
wire [5:0] v_g  = fb ? 6'd0 : g[7:2];
wire [5:0] v_b  = fb ? 6'd0 : b[7:2];
wire       v_hs = fb ? fb_hs : hs;
wire       v_vs = fb ? fb_vs : vs;
wire       v_hb = fb ? fb_hb : hblank;
wire       v_vb = fb ? fb_vb : vblank;

// En VGA y monocromo el Videl ya da 31 kHz o mas (SM124: 71 Hz): va sin
// scandoubler y con H y V separadas. En RGB y TV (15 kHz) el scandoubler
// sigue la opcion del firmware.
wire native_hi = (monitor == 2'b10) || (monitor == 2'b00) || fb;
wire sd_off    = scandoubler_disable | native_hi;

// Camino directo (clk_sys): modos con base de 32 MHz (RGB, TV, mono) y la
// imagen de respaldo
wire [5:0] d_r, d_g, d_b;
wire       d_hs, d_vs;

mist_video #(
	.COLOR_DEPTH(6),
	.SD_HCNT_WIDTH(11),
	.USE_BLANKS(1'b1),
	.OUT_COLOR_DEPTH(6),
	.BIG_OSD(BIG_OSD)
) mist_video (
	.clk_sys(clk_sys),
	.SPI_SCK(SPI_SCK),
	.SPI_SS3(SPI_SS3),
	.SPI_DI(SPI_DI),
	.R(v_r), .G(v_g), .B(v_b),
	.HBlank(v_hb), .VBlank(v_vb),
	.HSync(v_hs), .VSync(v_vs),
	.VGA_R(d_r), .VGA_G(d_g), .VGA_B(d_b),
	.VGA_VS(d_vs), .VGA_HS(d_hs),
	.ce_divider(3'd1),
	.scandoubler_disable(sd_off),
	.no_csync(no_csync | native_hi),
	.scanlines(2'b00),
	.ypbpr(ypbpr),
	.rotate(2'b00),
	.blend(1'b0)
);

// Camino VGA (clk_pix): los modos con base de 25,175 MHz pasan por una FIFO
// y salen con un reloj de pixel uniforme (ver falcon_vga_resync)
wire       use25;
wire [5:0] p_r, p_g, p_b;
wire       p_hs, p_vs, p_hb, p_vb;

// MAXW 640: los modos ST del TT traen 16 puntos de borde a cada lado (672);
// recortados (por defecto) caben en el 640x480 que esperan las capturadoras
falcon_vga_resync #(.MAXW(640)) vga_resync
(
	.clk(clk_sys),
	.reset(fb),
	.ce_pix(ce_pix),
	.r_in(r[7:2]), .g_in(g[7:2]), .b_in(b[7:2]),
	.hs_in(hs), .vs_in(vs), .hb_in(hblank), .vb_in(vblank),
	.crop(~status[13]),
	.use25(use25),
	.clk_pix(clk_pix),
	.r(p_r), .g(p_g), .b(p_b),
	.hs(p_hs), .vs(p_vs), .hb(p_hb), .vb(p_vb)
);

wire [5:0] v25_r, v25_g, v25_b;
wire       v25_hs, v25_vs;

mist_video #(
	.COLOR_DEPTH(6),
	.SD_HCNT_WIDTH(11),
	.USE_BLANKS(1'b1),
	.OUT_COLOR_DEPTH(6),
	.BIG_OSD(BIG_OSD)
) mist_video_vga (
	.clk_sys(clk_pix),
	.SPI_SCK(SPI_SCK),
	.SPI_SS3(SPI_SS3),
	.SPI_DI(SPI_DI),
	.R(p_r), .G(p_g), .B(p_b),
	.HBlank(p_hb), .VBlank(p_vb),
	.HSync(p_hs), .VSync(p_vs),
	.VGA_R(v25_r), .VGA_G(v25_g), .VGA_B(v25_b),
	.VGA_VS(v25_vs), .VGA_HS(v25_hs),
	.ce_divider(3'd1),
	.scandoubler_disable(1'b1),
	.no_csync(1'b1),
	.scanlines(2'b00),
	.ypbpr(1'b0),
	.rotate(2'b00),
	.blend(1'b0)
);

// a las patas: los dos caminos ya salen de registros; el cambio es estatico
assign VGA_R  = use25 ? v25_r  : d_r;
assign VGA_G  = use25 ? v25_g  : d_g;
assign VGA_B  = use25 ? v25_b  : d_b;
assign VGA_HS = use25 ? v25_hs : d_hs;
assign VGA_VS = use25 ? v25_vs : d_vs;

/////////////////  AUDIO  /////////////////////////
i2s i2s (
	.reset(1'b0),
	.clk(clk_sys),
	.clk_rate(32'd32_000_000),
	.sclk(I2S_BCK),
	.lrclk(I2S_LRCK),
	.sdata(I2S_DATA),
	.left_chan(audio_l),
	.right_chan(audio_r)
);

// LED de la placa, activo a nivel bajo: disquete o disco duro
assign LED = ~(fdd_led | hdd_led);

endmodule
