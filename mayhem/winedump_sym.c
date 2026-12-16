/*
 * File-input driver for `winedump sym <mangled-name>` (tools/winedump/msmangle.c, the MSVC C++
 * demangler that is a copy of msvcrt's __unDName).  The CLI takes the name as an argv string, which
 * a fuzzer cannot mutate, so this reads the input file and passes its content (up to the first NUL)
 * as that argument to winedump's own main() (compiled with -Dmain=winedump_cli_main).
 */
#include <stdio.h>
#include <stdlib.h>

int winedump_cli_main(int argc, char *argv[]);

int main(int argc, char *argv[])
{
    FILE *f;
    char *buf;
    long len;

    if (argc < 2 || !(f = fopen(argv[1], "rb"))) return 2;
    fseek(f, 0, SEEK_END);
    len = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (len < 0 || !(buf = malloc(len + 1))) return 2;
    len = (long)fread(buf, 1, len, f);
    fclose(f);
    buf[len] = 0;

    char *args[] = { "winedump", "sym", buf, NULL };
    return winedump_cli_main(3, args);
}
