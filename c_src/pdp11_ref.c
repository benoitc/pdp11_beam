/* pdp11_ref.c: the native reference.

   The same emulator, built for this machine, driven by a script and never
   by a clock: the console bytes and the cycle count it reports are what the
   WebAssembly build must reproduce exactly.

   usage: pdp11-ref [-o FILE] [-d DISK] [-s SLICE] [-c MAXCYCLES] [-t FILE]
                    SETUP SCRIPT

   SETUP   SIMH commands, one a line. The last line is "boot UNIT" or "go".
   SCRIPT  one step a line: EXPECT <tab> SEND. When the console has printed
           EXPECT, SEND is typed. Steps are taken in order. \r \n \t \e \\
           and \xHH are understood. A line starting with ; is a comment.
   -o      where the console bytes go (default: standard output)
   -d      the path that replaces %DISK% in SETUP
   -s      cycles per call of pdp11_run (default 100000; 0: one call)
   -c      give up after this many cycles (default 20000000000)
   -t      write a timeline there: for each line the console prints, the
           cycles and the instructions so far, then the line; and at the
           end how the slices ended, by CPU mode (use a small -s)

   The last line on standard error is the result:
     stop=CODE cycles=N instructions=N aborts=N steps=DONE/TOTAL */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "pdp11_host.h"

int pdp11_init (int flags);
char *pdp11_cmdbuf (void);
int pdp11_cmdbuf_size (void);
int pdp11_cmd (void);
int pdp11_boot (void);
int pdp11_go (void);
int pdp11_run (int n);
double pdp11_cycles (void);
double pdp11_instructions (void);
int pdp11_aborts (void);
int pdp11_psw (void);
int pdp11_waiting (void);
int pdp11_stop (void);

#define SCPE_STEP 73
#define MAX_STEPS 256
#define TAIL 256

struct step {
    unsigned char *expect;
    size_t elen;
    unsigned char *send;
    size_t slen;
    };

static struct step steps[MAX_STEPS];
static int nsteps = 0, cur = 0;
static unsigned char tail[TAIL];
static size_t tail_len = 0;
static unsigned char *keys = NULL;
static size_t keys_len = 0, keys_pos = 0, keys_cap = 0;
static FILE *out;
static FILE *timeline = NULL;
static char tline[160];
static size_t tline_len = 0;

void pdp11_con_out (int byte)
{
struct step *s;

fputc (byte, out);
if (timeline != NULL) {
    if (byte == '\n') {
        fprintf (timeline, "%12.0f %12.0f %.*s\n", pdp11_cycles (),
                 pdp11_instructions (), (int) tline_len, tline);
        tline_len = 0;
        }
    else if ((byte >= 32) && (byte < 127) && (tline_len < sizeof (tline)))
        tline[tline_len++] = (char) byte;
    }
if (cur >= nsteps)
    return;
if (tail_len == TAIL) {
    memmove (tail, tail + 1, TAIL - 1);
    tail_len = TAIL - 1;
    }
tail[tail_len++] = (unsigned char) byte;
s = &steps[cur];
if ((tail_len >= s->elen) &&
    (memcmp (tail + tail_len - s->elen, s->expect, s->elen) == 0)) {
    if (keys_len + s->slen > keys_cap) {
        keys_cap = (keys_len + s->slen) * 2;
        keys = realloc (keys, keys_cap);
        }
    memcpy (keys + keys_len, s->send, s->slen);
    keys_len += s->slen;
    cur = cur + 1;
    tail_len = 0;
    }
}

int pdp11_con_poll (void)
{
if (keys_pos >= keys_len)
    return -1;
return keys[keys_pos++];
}

void pdp11_idle (int ms)
{
}

static size_t unescape (const char *in, size_t n, unsigned char *o)
{
size_t i, len = 0;
char hex[3];

for (i = 0; i < n; i++) {
    if ((in[i] != '\\') || (i + 1 >= n)) {
        o[len++] = (unsigned char) in[i];
        continue;
        }
    i = i + 1;
    switch (in[i]) {
    case 'r': o[len++] = '\r'; break;
    case 'n': o[len++] = '\n'; break;
    case 't': o[len++] = '\t'; break;
    case 'e': o[len++] = 033; break;
    case 'x':
        if (i + 2 >= n)
            break;
        hex[0] = in[i + 1]; hex[1] = in[i + 2]; hex[2] = 0;
        o[len++] = (unsigned char) strtol (hex, NULL, 16);
        i = i + 2;
        break;
    default: o[len++] = (unsigned char) in[i]; break;
        }
    }
return len;
}

static int read_script (const char *path)
{
FILE *f = fopen (path, "r");
char line[1024], *tab;
size_t n;

if (f == NULL)
    return -1;
while (fgets (line, sizeof (line), f) != NULL) {
    n = strlen (line);
    while ((n > 0) && ((line[n - 1] == '\n') || (line[n - 1] == '\r')))
        line[--n] = 0;
    if ((n == 0) || (line[0] == ';'))
        continue;
    if (((tab = strchr (line, '\t')) == NULL) || (tab == line) ||
        (nsteps == MAX_STEPS)) {
        fclose (f);
        return -1;
        }
    steps[nsteps].expect = malloc (n + 1);
    steps[nsteps].send = malloc (n + 1);
    steps[nsteps].elen = unescape (line, (size_t) (tab - line),
                                   steps[nsteps].expect);
    steps[nsteps].slen = unescape (tab + 1, n - (size_t) (tab - line) - 1,
                                   steps[nsteps].send);
    nsteps = nsteps + 1;
    }
fclose (f);
return 0;
}

static const char *disk = "";

/* Put a line in the emulator's buffer, with %DISK% replaced. */

static int command (const char *line)
{
const char *mark = strstr (line, "%DISK%");
size_t n = strlen (line), d = strlen (disk);
char *buf = pdp11_cmdbuf ();

if (mark == NULL) {
    if (n >= (size_t) pdp11_cmdbuf_size ())
        return -1;
    memcpy (buf, line, n + 1);
    return 0;
    }
if (n - 6 + d >= (size_t) pdp11_cmdbuf_size ())
    return -1;
memcpy (buf, line, (size_t) (mark - line));
memcpy (buf + (mark - line), disk, d);
strcpy (buf + (mark - line) + d, mark + 6);
return 0;
}

int main (int argc, char *argv[])
{
const char *out_path = NULL;
int slice = 100000, i, r = 0, started = 0;
double max_cycles = 20e9, ended[5] = { 0, 0, 0, 0, 0 };
char line[1024];
size_t n;
FILE *setup;

for (i = 1; (i + 1 < argc) && (argv[i][0] == '-'); i = i + 2) {
    if (strcmp (argv[i], "-o") == 0)
        out_path = argv[i + 1];
    else if (strcmp (argv[i], "-d") == 0)
        disk = argv[i + 1];
    else if (strcmp (argv[i], "-s") == 0)
        slice = atoi (argv[i + 1]);
    else if (strcmp (argv[i], "-c") == 0)
        max_cycles = atof (argv[i + 1]);
    else if (strcmp (argv[i], "-t") == 0)
        timeline = fopen (argv[i + 1], "w");
    else break;
    }
if (argc - i != 2) {
    fprintf (stderr, "usage: pdp11-ref [-o FILE] [-d DISK] [-s SLICE]"
             " [-c MAXCYCLES] [-t FILE] SETUP SCRIPT\n");
    return 2;
    }
out = out_path? fopen (out_path, "wb"): stdout;
if ((out == NULL) || (read_script (argv[i + 1]) != 0) ||
    ((setup = fopen (argv[i], "r")) == NULL)) {
    fprintf (stderr, "pdp11-ref: cannot read the arguments\n");
    return 2;
    }
if ((r = pdp11_init (1)) != 0) {
    fprintf (stderr, "pdp11-ref: init: %d\n", r);
    return 1;
    }
while (!started && (fgets (line, sizeof (line), setup) != NULL)) {
    n = strlen (line);
    while ((n > 0) && ((line[n - 1] == '\n') || (line[n - 1] == '\r')))
        line[--n] = 0;
    if ((n == 0) || (line[0] == ';'))
        continue;
    if (strncmp (line, "boot ", 5) == 0) {
        r = command (line + 5)? -1: pdp11_boot ();
        started = 1;
        }
    else if (strcmp (line, "go") == 0) {
        r = pdp11_go ();
        started = 1;
        }
    else r = command (line)? -1: pdp11_cmd ();
    if (r != 0) {
        fprintf (stderr, "pdp11-ref: \"%s\": %d\n", line, r);
        return 1;
        }
    }
fclose (setup);
if (!started) {
    fprintf (stderr, "pdp11-ref: the setup has no boot or go line\n");
    return 1;
    }
do {
    r = pdp11_run (slice);
    if (pdp11_waiting ())
        ended[4] = ended[4] + 1;
    else ended[(pdp11_psw () >> 14) & 3] = ended[(pdp11_psw () >> 14) & 3] + 1;
    } while ((r == SCPE_STEP) && (pdp11_cycles () < max_cycles));
if (timeline != NULL) {
    fprintf (timeline, "slices ended: kernel %.0f supervisor %.0f user %.0f"
             " waiting %.0f\n", ended[0], ended[1], ended[3], ended[4]);
    fclose (timeline);
    }
fflush (stdout);
fprintf (stderr, "stop=%d cycles=%.0f instructions=%.0f aborts=%d steps=%d/%d\n",
         r, pdp11_cycles (), pdp11_instructions (), pdp11_aborts (),
         cur, nsteps);
pdp11_stop ();
if (out != stdout)
    fclose (out);
return 0;
}
