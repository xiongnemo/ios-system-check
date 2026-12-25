// The ABI of /dev/hakios-ir, the Redmi K40 port's infrared LED (the IR tab, ir.m): the ioctls, the frame and the status
// as the port's kernel has them. Written to match hakios-alioth's
//     devices/redmi-k40/overlays/xnu/files/bsd/sys/hakios.ir.h     (branch w25-ir, a6b2f32f)
// -- the same names, numbers and layouts, the kernel's comments shortened -- so that the app builds without the port's
// tree. The kernel's driver is that tree's bsd/dev/hakios.ir.c (boot-arg ir=N: 0, the default, no node; 1, probe and
// status only, frames refused with EPERM; 2, frames too). A change there must be made here as well: the asserts at the
// end hold the two structures' sizes and the three ioctl numbers.
#ifndef SYSTEMCHECK_IR_H
#define SYSTEMCHECK_IR_H

#include <stdint.h>
#include <sys/ioccom.h>

#define HAKIOS_IR_DEVICE        "/dev/hakios-ir"

/* a frame's limits (the kernel refuses others: EINVAL, or EMSGSIZE for a mark or a frame too long) */
#define HAKIOS_IR_CARRIER_MIN   30000u          /* Hz */
#define HAKIOS_IR_CARRIER_MAX   56000u
#define HAKIOS_IR_TIMES_MAX     512u
#define HAKIOS_IR_TIME_MIN      6u              /* us */
#define HAKIOS_IR_MARK_MAX      10000u          /* us: the longest the light may stay on */
#define HAKIOS_IR_TOTAL_MAX     600000u         /* us */

struct hakios_ir_frame {
	uint32_t carrier_hz;
	uint32_t count;                         /* times used */
	uint32_t times_us[HAKIOS_IR_TIMES_MAX]; /* on, off, on, ... */
};

/* why the last probe or frame ended (hakios_ir_status.step) */
enum hakios_ir_step {
	HAKIOS_IR_STEP_NONE,                    /* not tried yet */
	HAKIOS_IR_STEP_OK,
	HAKIOS_IR_STEP_MAP,                     /* a block's registers could not be mapped */
	HAKIOS_IR_STEP_BUS_CLOCK,               /* QUP wrapper 0's bus clocks stay off */
	HAKIOS_IR_STEP_PROTOCOL,                /* serial engine 2's firmware is not SPI */
	HAKIOS_IR_STEP_DMA,                     /* the engine's own DMA interface is off */
	HAKIOS_IR_STEP_BUSY,                    /* the engine is running somebody else's command */
	HAKIOS_IR_STEP_RATE,                    /* no source clock divides exactly into the sample rate */
	HAKIOS_IR_STEP_ENGINE_CLOCK,            /* the engine's own clock stays off */
	HAKIOS_IR_STEP_MEMORY,                  /* no memory for the waveform */
	HAKIOS_IR_STEP_TIMEOUT,                 /* the transfer did not end (the engine was stopped) */
	HAKIOS_IR_STEP_TRANSFER,                /* the engine or its DMA reported an error */
	HAKIOS_IR_STEP_STUCK,                   /* ... or would not stop: no more sending until the next boot */
	HAKIOS_IR_STEP_SMMU,                    /* no way through the SMMU for stream 0x5a3 */
};

#define HAKIOS_IR_STEP_NAMES { "none", "ok", "map", "bus clock", "protocol", "dma", "busy", "rate", "engine clock", \
	                       "memory", "timeout", "transfer", "stuck", "smmu" }
#define HAKIOS_IR_STEPS         14u

/* hakios_ir_status.smmu_route */
#define HAKIOS_IR_ROUTE_NONE    0u              /* not set up (yet) */
#define HAKIOS_IR_ROUTE_OURS    1u              /* a free match register and context of the driver's own */
#define HAKIOS_IR_ROUTE_BYPASS  2u              /* the stream passes untranslated (somebody's match register, or the
						   whole SMMU): physical addresses */

struct hakios_ir_status {
	/* ---- the first 112 bytes ---- */
	uint32_t step;
	uint32_t frames, errors;                /* frames sent; probes and frames that failed on the hardware */
	/* the hardware as found, before anything was changed */
	uint32_t pins[4];                       /* GPIO115 to 118 (MISO, MOSI = the LED, CLK, CS), control registers */
	uint32_t clock_vote;                    /* GCC 0x52008 */
	uint32_t firmware;                      /* GENI_FW_REVISION_RO ([15:8] protocol, 1 = SPI) */
	uint32_t fifo_off, dma_on;              /* GENI_IF_DISABLE_RO bit 0, DMA_IF_EN_RO bit 0 */
	uint32_t source_hz[8];                  /* the engine clock's presets (DFS levels; [0] the one rate without DFS) */
	/* the last frame (the probe: the rate it would use) */
	uint32_t engine_hz, divider;
	uint32_t period, high;                  /* samples of a carrier cycle, and of its lit part */
	uint32_t samples, words;
	uint32_t dma_status, irq_status;        /* SE_DMA_TX_IRQ_STAT, SE_GENI_M_IRQ_STATUS at the frame's end */
	uint32_t elapsed_us;
	/* ---- the K40's (144 bytes) ---- */
	uint32_t level;                         /* ir= as the kernel uses it (1 or 2) */
	uint32_t fifo_depth, fifo_width;        /* SE_HW_PARAM_0: TX FIFO words, bits per word */
	uint32_t se_status;                     /* SE_GENI_STATUS at the last probe or frame's start */
	uint32_t clk_sel, m_clk_cfg;            /* SE_GENI_CLK_SEL, GENI_SER_M_CLK_CFG as found */
	uint32_t preset, dfs;                   /* the DFS level chosen (~0: none); 1 = the clock runs from presets */
	uint32_t qup_version;                   /* QUP wrapper 0's QUPV3_HW_VER ([31:28] major, [27:16] minor) */
	uint32_t oversampling;                  /* 2 on QUP v1.0, else 1 */
	uint32_t cbcr[5];                       /* as found: m_ahb, s_ahb, core, core_2x, se2 (bit 31 = off) */
	uint32_t clock_vote_after;              /* GCC 0x52008 once the IR's own bit (12) was put back */
	uint32_t pins_after[4];                 /* GPIO115 to 118 at the last probe or frame's end */
	uint32_t pins_io[4];                    /* their IO registers as found */
	uint32_t smmu_scr0;
	uint32_t smmu_match;                    /* a match register somebody set for stream 0x5a3 (~0: none) */
	uint32_t smmu_match_s2cr;               /* ... and where it sends the stream */
	uint32_t smmu_slot;                     /* the free match register the driver's would take / took (~0: none) */
	uint32_t smmu_context;                  /* the free context the driver's would take / took (~0: none) */
	uint32_t smmu_fsr;                      /* the driver's context's fault status after the last frame */
	uint32_t smmu_route;                    /* HAKIOS_IR_ROUTE_* */
	uint32_t reserved[5];
};

#define HAKIOS_IR_SEND          _IOW('i', 1, struct hakios_ir_frame)
#define HAKIOS_IR_STATUS        _IOR('i', 2, struct hakios_ir_status)
#define HAKIOS_IR_PROBE         _IOR('i', 3, struct hakios_ir_status)

/* (the sizes are in the ioctl numbers: a structure of another size would be another request, ENOTTY) */
_Static_assert(sizeof(struct hakios_ir_frame) == 2056, "struct hakios_ir_frame is 2056 bytes (sys/hakios.ir.h)");
_Static_assert(sizeof(struct hakios_ir_status) == 256, "struct hakios_ir_status is 256 bytes (sys/hakios.ir.h)");
_Static_assert(HAKIOS_IR_SEND == 0x88086901u, "HAKIOS_IR_SEND is _IOW('i', 1, 2056 bytes)");
_Static_assert(HAKIOS_IR_STATUS == 0x41006902u, "HAKIOS_IR_STATUS is _IOR('i', 2, 256 bytes)");
_Static_assert(HAKIOS_IR_PROBE == 0x41006903u, "HAKIOS_IR_PROBE is _IOR('i', 3, 256 bytes)");

#endif /* SYSTEMCHECK_IR_H */
