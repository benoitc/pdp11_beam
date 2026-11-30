/* pdp11_host.h: what the emulator asks of its host.

   Included before every SIMH source file (-include). The three console
   functions are imports of the WebAssembly module, and plain functions of
   the driver in the native reference build. */

#ifndef PDP11_HOST_H_
#define PDP11_HOST_H_

#if defined (__wasm__)
#define PDP11_IMPORT(name) \
    __attribute__ ((import_module ("pdp11"), import_name (name)))
#define PDP11_EXPORT(name) __attribute__ ((export_name (name)))
#include <arpa/inet.h>                          /* htonl for sim_ether.c */
int system (const char *command);               /* not in the WASI libc */
#else
#define PDP11_IMPORT(name)
#define PDP11_EXPORT(name)
#endif

/* The guest printed a byte on its console. */
PDP11_IMPORT ("con_out") void pdp11_con_out (int byte);

/* A key for the guest: 0 to 255, or -1 when none is waiting. */
PDP11_IMPORT ("con_poll") int pdp11_con_poll (void);

/* The guest has nothing to do for ms milliseconds. The host may return
   early, when a key arrives. */
PDP11_IMPORT ("idle") void pdp11_idle (int ms);

#endif
