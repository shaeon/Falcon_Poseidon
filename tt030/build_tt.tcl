# Paso previo a la compilacion del TT030 (se ejecuta en tt030/):
#  - build_id.v con la fecha de compilacion (version del OSD)
#  - las tablas que el core lee con $readmemh/$readmemb (rutas relativas al
#    proyecto: rtl/falcon/...) y las de la FPU
#  - tres ficheros del core parcheados en rtl/falcon/ (el submodulo no se toca)
set buildDate [clock format [clock seconds] -format %y%m%d]
set outputFile [open "build_id.v" "w"]
puts $outputFile "`define BUILD_DATE \"$buildDate\""
close $outputFile

foreach f {fpu_ucode.hex fpu_const.hex fpu_disp.hex} {
	file copy -force ../rtl/fpu/$f $f
}

set core ../TT030_MiSTer/rtl/falcon
file mkdir rtl/falcon
foreach f {falcon_optbl.mem falcon_psg_vol.mem} {
	file copy -force $core/$f rtl/falcon/$f
}

# Copia $name del core a rtl/falcon/ con las sustituciones {viejo nuevo ...};
# si alguna no aparece, la compilacion se para
proc parchea {core name subs} {
	set fi [open $core/$name r]
	set src [read $fi]
	close $fi
	foreach {old new} $subs {
		set n [string first $old $src]
		if {$n < 0} { error "build_tt.tcl: no se ha podido parchear $name: $old" }
		set src [string replace $src $n [expr {$n + [string length $old] - 1}] $new]
	}
	set fo [open rtl/falcon/$name w]
	puts -nonewline $fo $src
	close $fo
}

# Videl: la base de 25,175 MHz en relacion exacta 48/61 con clk_sys (VCO de
# 1537,5 MHz / 48 y / 61, como en el Falcon): la FIFO de falcon_vga_resync no
# deriva. Pixel VGA a 25,205 MHz, 31,51 kHz / 59,97 Hz.
parchea $core falcon_videl.sv {
	"localparam \[FW-1:0\] F25  = FW'(25175000 / FG);"
	"localparam \[FW-1:0\] F25  = FW'(48);   // Poseidon: clk_pix/clk_sys = 48/61"
	"localparam \[FW-1:0\] F32  = FW'(32000000 / FG);"
	"localparam \[FW-1:0\] F32  = FW'(61);"
	"localparam \[FW-1:0\] FCLK = FW'(CLK_HZ / FG);"
	"localparam \[FW-1:0\] FCLK = FW'(61);"
}

# TT-RAM: la SDRAM de la Poseidon tiene 32 MB; los 16 primeros son el espacio
# de 24 bits (ST-RAM hasta 10 MB, TOS, cartucho, buzon de la FPU) y los otros
# 16 la TT-RAM ($01000000-$01FFFFFF). La opcion 1 de ttram_sel (64 MB en
# MiSTer) pasa a ser 16 MB, en la decodificacion de la CPU y en el limite del
# DMA del SCSI.
parchea $core falcon_cpubus.sv {
	"a\[31:24\] < ((ttram_sel == 2'd1) ? 8'h05 :"
	"a\[31:24\] < ((ttram_sel == 2'd1) ? 8'h02 :"
}
parchea $core falcon_system.sv {
	"ttram_sel == 2'd1 ? 29'h5000000 :"
	"ttram_sel == 2'd1 ? 29'h2000000 :"
}
