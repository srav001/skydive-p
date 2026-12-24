// Stdin/stdout benchmark adapter for a separately supplied lfm.h engine.
// The profiler measures only this persistent child, not the Python fixtures.
#include "lfm.h"
#include <cstdio>
#include <cstring>
#include <vector>

static void append(int token, void *user) {
    static_cast<std::vector<int> *>(user)->push_back(token);
}

int main(int argc, char **argv) {
    if (argc != 5) return 2;
    char message[4096] = {};
    const char *draft = strcmp(argv[2], "-") ? argv[2] : nullptr;
    lfm_engine *engine = lfm_open(argv[1], draft, 4096, 3840, 15, message, sizeof message);
    if (!engine || (strcmp(argv[3], "-") && lfm_open_vision(engine, argv[3], argv[4], message, sizeof message))) {
        fprintf(stderr, "%s\n", message);
        return 3;
    }
    int header[7];
    while (fread(header, sizeof(int), 7, stdin) == 7) {
        const auto [w, h, rows, cols, count, limit, eos] = header;
        if (count < 1 || count > 3840 || limit < 1 || limit > 160 ||
            w < 0 || h < 0 || w > 4096 || h > 4096 || (w == 0) != (h == 0) ||
            rows < 0 || cols < 0 || rows > 4096 || cols > 4096 || rows % 32 || cols % 32 ||
            (w > 0 && (rows == 0 || cols == 0 || rows * cols / 1024 > count))) return 4;
        std::vector<unsigned char> pixels(w * h * 3);
        std::vector<int> tokens(count), output;
        if (fread(tokens.data(), sizeof(int), count, stdin) != tokens.size() ||
            fread(pixels.data(), 1, pixels.size(), stdin) != pixels.size()) return 5;
        lfm_picture picture = {pixels.data(), w, h, rows, cols};
        lfm_stats stats;
        if (lfm_generate(engine, tokens.data(), count, w ? &picture : nullptr, w ? 1 : 0, limit, eos,
                         15, 0.f, 50, 42, 1.1f, 0, append, &output, &stats, message, sizeof message)) {
            fprintf(stderr, "%s\n", message);
            return 6;
        }
        const int length = int(output.size());
        fwrite(&length, sizeof(int), 1, stdout);
        fwrite(output.data(), sizeof(int), length, stdout);
        fflush(stdout);
    }
    lfm_close(engine);
}
