/* pdp11_host.c: the host side of SIMH, for a host that is not an operating
   system: console, timer, and a network that is not there.

   SIMH keeps these in per-system sections of sim_console.c, sim_timer.c and
   in sim_sock.c. With PDP11_HOST defined those sections are empty and this
   file answers, the same way in the WebAssembly module and in the native
   reference build. */

#include "sim_defs.h"
#include "sim_sock.h"
#include <time.h>

/* Console. The host owns the terminal: there is no mode to set, and no key
   is kept for the simulator, so Ctrl-E reaches the guest. */

t_stat sim_ttinit (void)
{
return SCPE_OK;
}

t_stat sim_ttrun (void)
{
return SCPE_OK;
}

t_stat sim_ttcmd (void)
{
return SCPE_OK;
}

t_stat sim_ttclose (void)
{
return SCPE_OK;
}

t_stat sim_os_poll_kbd (void)
{
int c = pdp11_con_poll ();

if (c < 0)
    return SCPE_OK;
return (c & 0377) | SCPE_KFLAG;
}

t_stat sim_os_putchar (int32 out)
{
pdp11_con_out (out & 0377);
return SCPE_OK;
}

/* Timer. rtc_avail is cleared for a deterministic run: the clock then ticks
   every fixed number of instructions and wall time is never read to pace
   the guest. pdp11_tick_floor is the fewest instructions a calibrated tick
   may last: ten times what one tick costs an idle 2.11BSD (293, see
   test/audit/PERF.md), so that the clock takes at most a tenth of a slow
   machine. */

t_bool rtc_avail = TRUE;
int32 pdp11_tick_floor = 2930;

uint32 sim_os_msec (void)
{
struct timespec ts;

if (clock_gettime (CLOCK_MONOTONIC, &ts) != 0)
    return 0;
return (uint32) ((uint32) ts.tv_sec * 1000u + (uint32) (ts.tv_nsec / 1000000));
}

void sim_os_sleep (unsigned int sec)
{
pdp11_idle ((int) (sec * 1000));
}

uint32 sim_os_ms_sleep_init (void)
{
return 1;
}

uint32 sim_os_ms_sleep (unsigned int msec)
{
uint32 stime = sim_os_msec ();

pdp11_idle ((int) msec);
return sim_os_msec () - stime;
}

/* Network: none. Every attach to a port or a host fails. */

int sim_parse_addr (const char *cptr, char *host, size_t hostlen,
                    const char *default_host, char *port, size_t port_len,
                    const char *default_port, const char *validate_addr)
{
return -1;
}

int sim_parse_addr_ex (const char *cptr, char *host, size_t hostlen,
                       const char *default_host, char *port, size_t port_len,
                       char *localport, size_t local_port_len,
                       const char *default_port)
{
return -1;
}

int sim_addr_acl_check (const char *validate_addr, const char *acl)
{
return -1;
}

SOCKET sim_master_sock_ex (const char *hostport, int *parse_status,
                           int opt_flags)
{
if (parse_status)
    *parse_status = -1;
return INVALID_SOCKET;
}

SOCKET sim_connect_sock_ex (const char *sourcehostport, const char *hostport,
                            const char *default_host,
                            const char *default_port, int opt_flags)
{
return INVALID_SOCKET;
}

SOCKET sim_accept_conn_ex (SOCKET master, char **connectaddr, int opt_flags)
{
return INVALID_SOCKET;
}

int sim_check_conn (SOCKET sock, int rd)
{
return -1;
}

int sim_read_sock (SOCKET sock, char *buf, int nbytes)
{
return -1;
}

int sim_write_sock (SOCKET sock, const char *msg, int nbytes)
{
return -1;
}

void sim_close_sock (SOCKET sock)
{
}

const char *sim_get_err_sock (const char *emsg)
{
return "no network";
}

SOCKET sim_err_sock (SOCKET sock, const char *emsg)
{
return INVALID_SOCKET;
}

int sim_getnames_sock (SOCKET sock, char **socknamebuf, char **peernamebuf)
{
return -1;
}

void sim_init_sock (void)
{
}

void sim_cleanup_sock (void)
{
}

#if defined (__wasm__)

/* SIMH's "!" command. There is no shell to run. */

int system (const char *command)
{
return -1;
}

#endif
