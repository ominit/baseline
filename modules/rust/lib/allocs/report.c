#define _GNU_SOURCE
#include "capture.h"
#include <elfutils/libdwfl.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct symbol {
    uintptr_t start, end;
    const char *name;
};

struct table {
    size_t count;
    struct symbol symbols[];
};

static int order(const void *a, const void *b) {
    const struct symbol *x = a, *y = b;
    return (x->start > y->start) - (x->start < y->start);
}

static int contains(const void *key, const void *value) {
    uintptr_t pc = *(const uintptr_t *)key;
    const struct symbol *s = value;
    return pc < s->start ? -1 : pc >= s->end;
}

// dwfl_module_addrname scans the entire symbol table on each frame.
static struct table *index_symbols(Dwfl_Module *module) {
    int n = dwfl_module_getsymtab(module);
    struct table *table = calloc(1, sizeof *table + (n > 0 ? n : 0) * sizeof(struct symbol));
    if (!table) {
        perror("index allocation symbols");
        exit(1);
    }
    for (int i = 0; i < n; ++i) {
        GElf_Sym sym;
        const char *name = dwfl_module_getsym(module, i, &sym, NULL);
        if (name && *name && GELF_ST_TYPE(sym.st_info) == STT_FUNC && sym.st_size)
            table->symbols[table->count++] = (struct symbol){
                sym.st_value, sym.st_value + sym.st_size, name
            };
    }
    qsort(table->symbols, table->count, sizeof(struct symbol), order);
    return table;
}

static int release(Dwfl_Module *module, void **cache, const char *name, Dwarf_Addr base, void *arg) {
    free(*cache);
    return DWARF_CB_OK;
}

static void frame(Dwfl *dwfl, uintptr_t pc) {
    Dwfl_Module *module = dwfl_addrmodule(dwfl, pc);
    if (!module) {
        printf("\t[unknown]\t[unresolved]");
        return;
    }
    void **cache;
    const char *path = dwfl_module_info(module, &cache, NULL, NULL, NULL, NULL, NULL, NULL);
    if (!*cache)
        *cache = index_symbols(module);
    const struct table *table = *cache;
    const struct symbol *entry = bsearch(&pc, table->symbols, table->count, sizeof(struct symbol), contains);
    printf("\t%s\t%s", path ? basename(path) : "[unknown]", entry ? entry->name : "[unresolved]");
}

static Dwfl *load_maps(int dir, unsigned id) {
    static const Dwfl_Callbacks callbacks = {
        .find_elf = dwfl_linux_proc_find_elf,
        .find_debuginfo = dwfl_standard_find_debuginfo,
    };
    char name[32];
    snprintf(name, sizeof name, "maps-%u", id);
    FILE *maps = fdopen(openat(dir, name, O_RDONLY | O_CLOEXEC), "r");
    if (!maps) {
        perror("read allocation process maps");
        exit(1);
    }
    Dwfl *dwfl = dwfl_begin(&callbacks);
    if (!dwfl || dwfl_linux_proc_maps_report(dwfl, maps) || dwfl_report_end(dwfl, NULL, NULL)) {
        fprintf(stderr, "Cannot read recorded load addresses.\n");
        exit(1);
    }
    fclose(maps);
    return dwfl;
}

void report(struct capture *data, int dir, enum scope scope) {
    printf("%s\n", scope == SECTION ? "sections" : "whole test");
    unsigned images = data->images;
    for (unsigned id = 1; id <= images; ++id) {
        Dwfl *dwfl = NULL;
        for (unsigned i = 0; i < SITES; ++i) {
            struct site *site = &data->sites[i];
            if (site->image != id || site->scope != scope)
                continue;
            if (!dwfl)
                dwfl = load_maps(dir, id);
            printf("%" PRIuFAST64 "\t%" PRIuFAST64, atomic_load(&site->calls), atomic_load(&site->bytes));
            for (int j = 0; j < FRAMES && site->frames[j]; ++j)
                frame(dwfl, (uintptr_t)site->frames[j] - 1);
            putchar('\n');
        }
        if (dwfl) {
            dwfl_getmodules(dwfl, release, NULL, 0);
            dwfl_end(dwfl);
        }
    }
}
