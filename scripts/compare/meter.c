// Sample only the inference executable launched in place of this process.
// Child closes the inherited pipes so it cannot keep an inference request alive.
#include <libproc.h>
#include <sys/resource.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <signal.h>
static volatile sig_atomic_t done = 0;
static void stop(int sig) { done = 1; }
int main(int argc, char **argv) {
    char *exe = getenv("PROFILE_EXE"), *out = getenv("PROFILE_OUTPUT");
    if (!exe || !out) return 2;
    pid_t parent = getpid(), pid = fork();
    if (pid < 0) return 3;
    if (pid) {
        argv[0] = exe;
        execv(exe, argv);
        return 4;
    }
    signal(SIGTERM, stop);
    close(0); close(1); close(2);
    mach_timebase_info_data_t clock;
    mach_timebase_info(&clock);
    double units = (double)clock.numer / clock.denom / 1e9;
    struct rusage_info_v6 latest = {0}, sample;
    unsigned long long peak = 0, n = 0;
    while (!done && getppid() == parent && proc_pid_rusage(parent, RUSAGE_INFO_V6, (rusage_info_t *)&sample) == 0) {
        latest = sample;
        if (peak < latest.ri_resident_size) peak = latest.ri_resident_size;
        n++;
        usleep(40000);
    }
    FILE *f = fopen(out, "w");
    if (!f) return 5;
    fprintf(f, "{\"samples\":%llu,\"footprintMiB\":%.2f,\"peakResidentMiB\":%.2f,\"neuralMiB\":%.2f,\"userCPU\":%.3f,\"systemCPU\":%.3f,\"joules\":%.3f}\n",
        n, latest.ri_lifetime_max_phys_footprint / 1048576., peak / 1048576., latest.ri_lifetime_max_neural_footprint / 1048576.,
        latest.ri_user_time * units, latest.ri_system_time * units, latest.ri_energy_nj / 1e9);
    return fclose(f);
}
