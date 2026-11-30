/* pdp11_front.c: the entry points a host calls.

   Included at the end of scp.c (see simh.patch), because the simulator's
   state is static there. SIMH's own main loop reads commands from a terminal
   and runs the machine until it stops. A host that is a program wants two
   things that loop cannot give: commands as calls, and the machine run a
   bounded number of instructions at a time. Each function below is the part
   of main() or run_cmd() it names, and nothing else.

   A host calls, in this order:

     pdp11_init (flags)          once
     pdp11_cmdbuf (), pdp11_cmd  for each set-up command (set, attach, ...)
     pdp11_boot or pdp11_go      once
     pdp11_run (n)               again and again, until it returns something
                                 other than SCPE_STEP (73)
     pdp11_stop ()               once

   Every function returns a SIMH status: 0 is success. */

extern int32 pdp11_abort_count;
extern int32 saved_PC, PSW, wait_state;
extern double pdp11_idle_cycles;
extern t_bool rtc_avail;

#define PDP11_DETERMINISTIC 1                   /* pdp11_init flag */

static char pdp11_line[CBUFSIZE];

static t_stat pdp11_slice_svc (UNIT *uptr)
{
return SCPE_STEP;
}

static UNIT pdp11_slice_unit = { UDATA (&pdp11_slice_svc, 0, 0) };

/* What main() does before its command loop. */

PDP11_EXPORT ("pdp11_init") int pdp11_init (int flags)
{
t_stat stat;

sim_prog_name = "pdp11";
sim_switches = 0;
sim_quiet = 1;
rtc_avail = (flags & PDP11_DETERMINISTIC)? FALSE: TRUE;
sim_init_sock ();
sim_finit ();
stop_cpu = 0;
sim_interval = 0;
sim_time = sim_rtime = 0;
noqueue_time = 0;
sim_clock_queue = NULL;
sim_is_running = 0;
sim_log = NULL;
if (sim_emax <= 0)
    sim_emax = 1;
sim_timer_init ();
if ((stat = sim_ttinit ()) != SCPE_OK)
    return stat;
if ((sim_eval = (t_value *) calloc (sim_emax, sizeof (t_value))) == NULL)
    return SCPE_MEM;
if ((stat = reset_all_p (0)) != SCPE_OK)
    return stat;
if ((stat = sim_brk_init ()) != SCPE_OK)
    return stat;
if (sim_dflt_dev == NULL)
    sim_dflt_dev = sim_devices[0];
return SCPE_OK;
}

/* Where the host writes a command line, or a unit name, as a C string. */

PDP11_EXPORT ("pdp11_cmdbuf") char *pdp11_cmdbuf (void)
{
return pdp11_line;
}

PDP11_EXPORT ("pdp11_cmdbuf_size") int pdp11_cmdbuf_size (void)
{
return CBUFSIZE;
}

/* One pass of main()'s command loop on the line in the buffer. The commands
   that run the machine or read a command file are refused: they would not
   return. */

PDP11_EXPORT ("pdp11_cmd") int pdp11_cmd (void)
{
char gbuf[CBUFSIZE], *cptr;
CTAB *cmdp;

pdp11_line[CBUFSIZE - 1] = 0;
cptr = get_glyph (pdp11_line, gbuf, 0);
sim_switches = 0;
if ((cmdp = find_cmd (gbuf)) == NULL)
    return SCPE_UNK;
if ((cmdp->action == &run_cmd) || (cmdp->action == &do_cmd))
    return SCPE_NOFNC;
return cmdp->action (cmdp->arg, cptr);
}

/* The part of run_cmd() common to every way of starting. */

static t_stat pdp11_prep (void)
{
uint32 i, j;
t_stat r;
DEVICE *dptr;
UNIT *uptr;

for (i = 1; (dptr = sim_devices[i]) != NULL; i++) {     /* reposition all */
    for (j = 0; j < dptr->numunits; j++) {              /* seq devices */
        uptr = dptr->units + j;
        if ((uptr->flags & (UNIT_ATT + UNIT_SEQ)) == (UNIT_ATT + UNIT_SEQ) &&
            (uptr->dynflags & UNIT_PIPE) == 0)
            sim_fseek (uptr->fileref, uptr->pos, SEEK_SET);
        }
    }
stop_cpu = 0;
if (sim_ttrun () != SCPE_OK)
    return SCPE_TTYERR;
if ((r = sim_check_console (30)) != SCPE_OK)
    return r;
sim_is_running = 1;
sim_brk_clract ();
sim_rtcn_init_all ();
return SCPE_OK;
}

/* run_cmd (RU_BOOT) up to the point where it would run: reset the machine
   and load the bootstrap of the unit named in the buffer. */

PDP11_EXPORT ("pdp11_boot") int pdp11_boot (void)
{
char gbuf[CBUFSIZE], *cptr;
int32 unitno;
t_stat r;
DEVICE *dptr;
UNIT *uptr;

pdp11_line[CBUFSIZE - 1] = 0;
sim_switches = 0;
cptr = get_glyph (pdp11_line, gbuf, 0);
if (*gbuf == 0)
    return SCPE_2FARG;
if (*cptr != 0)
    return SCPE_2MARG;
dptr = find_unit (gbuf, &uptr);
if (dptr == NULL)
    return SCPE_NXDEV;
if (uptr == NULL)
    return SCPE_NXUN;
if (dptr->boot == NULL)
    return SCPE_NOFNC;
if (uptr->flags & UNIT_DIS)
    return SCPE_UDIS;
if ((uptr->flags & UNIT_ATTABLE) && !(uptr->flags & UNIT_ATT))
    return SCPE_UNATT;
unitno = (int32) (uptr - dptr->units);
if ((r = run_boot_prep ()) != SCPE_OK)
    return r;
if ((r = dptr->boot (unitno, dptr)) != SCPE_OK)
    return r;
return pdp11_prep ();
}

/* run_cmd (RU_CONT): go on from the current program counter. */

PDP11_EXPORT ("pdp11_go") int pdp11_go (void)
{
return pdp11_prep ();
}

/* Run at most n simulated cycles. The answer is SCPE_STEP when the slice
   ran out, and the simulator's stop code otherwise: the CPU halted, or a
   device stopped the run. With n = 0 the run has no bound. */

PDP11_EXPORT ("pdp11_run") int pdp11_run (int n)
{
t_stat r;

if (n > 0)
    sim_activate (&pdp11_slice_unit, n);
r = sim_instr ();
sim_cancel (&pdp11_slice_unit);
return r;
}

/* Simulated cycles since pdp11_init: instructions run, plus the cycles the
   guest spent waiting for an interrupt. */

PDP11_EXPORT ("pdp11_cycles") double pdp11_cycles (void)
{
return sim_gtime ();
}

/* Instructions really executed. */

PDP11_EXPORT ("pdp11_instructions") double pdp11_instructions (void)
{
return sim_gtime () - pdp11_idle_cycles;
}

/* Where the CPU is, as of the end of the last pdp11_run: the program
   counter, the processor status word (its two top bits are the mode: 0
   kernel, 1 supervisor, 3 user), and whether it waits for an interrupt. */

PDP11_EXPORT ("pdp11_pc") int pdp11_pc (void)
{
return saved_PC;
}

PDP11_EXPORT ("pdp11_psw") int pdp11_psw (void)
{
return PSW;
}

PDP11_EXPORT ("pdp11_waiting") int pdp11_waiting (void)
{
return wait_state;
}

/* Faults the CPU took through setjmp/longjmp. */

PDP11_EXPORT ("pdp11_aborts") int pdp11_aborts (void)
{
return pdp11_abort_count;
}

/* What main() does when its loop ends: flush and close every attached
   file. */

PDP11_EXPORT ("pdp11_stop") int pdp11_stop (void)
{
sim_is_running = 0;
detach_all (0, TRUE);
sim_set_deboff (0, NULL);
sim_set_logoff (0, NULL);
sim_ttclose ();
return SCPE_OK;
}
