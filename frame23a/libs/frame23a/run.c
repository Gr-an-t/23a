#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "frame23a/fsutil.h"
#include "frame23a/run.h"
#include "frame23a/scan.h"
#include "frame23a/sheet.h"
#include "frame23a/strip_meta.h"

static char *g_tmpdir = NULL;

static void cleanup_tmpdir(void) {
    if (!g_tmpdir) return;
    fs_rmtree(g_tmpdir);
    free(g_tmpdir);
    g_tmpdir = NULL;
}

static void on_signal(int sig) {
    cleanup_tmpdir();
    _exit(128 + sig);
}

static char *make_tmpdir(void) {
    g_tmpdir = fs_tempdir_create();
    if (!g_tmpdir) {
        fprintf(stderr, "error: cannot create temporary directory\n");
        return NULL;
    }

    atexit(cleanup_tmpdir);
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    signal(SIGHUP, on_signal);

    return g_tmpdir;
}

char *run_default_output(const char *input, const char *leaf, int up) {
    /* realpath first: the folder holding a bare relative name like clip.mp4 is
     * not knowable until the path is absolute, and neither is its parent. */
    char *abs = realpath(input, NULL);
    if (!abs) {
        fprintf(stderr, "error: cannot resolve path: %s\n", input);
        return NULL;
    }

    char *base = fs_is_dir(abs) ? fs_strdup(abs) : fs_dirname_dup(abs);
    free(abs);
    if (!base) return NULL;

    if (up) {
        char *parent = fs_dirname_dup(base);
        free(base);
        if (!parent) return NULL;
        base = parent;
    }

    char *out = fs_path_join(base, leaf);
    free(base);
    return out;
}

/*
 * Two videos with the same stem in different subfolders would otherwise
 * silently overwrite one another under -R. Names already claimed in this run
 * get a suffix; names from previous runs are overwritten as normal.
 */
static char *claim_stem(pathlist_t *used, const char *stem) {
    char candidate[512];
    snprintf(candidate, sizeof(candidate), "%s", stem);

    for (int n = 2; n < 1000; n++) {
        int taken = 0;
        for (int i = 0; i < used->count; i++) {
            if (strcmp(used->items[i], candidate) == 0) {
                taken = 1;
                break;
            }
        }
        if (!taken) break;

        snprintf(candidate, sizeof(candidate), "%s_%d", stem, n);
    }

    pathlist_push(used, candidate);
    return fs_strdup(candidate);
}

/*
 * Only ever called for a destination frame23a chose for itself. A folder the
 * user named with -o may be one they keep media in, and stamping that would
 * quietly make it invisible to every later run.
 */
static void mark_output(const char *root, int dry_run) {
    if (!root || dry_run) return;

    char *marker = fs_path_join(root, SCAN_OUTPUT_MARKER);
    if (!marker) return;

    if (!fs_is_file(marker) && fs_mkdir_p(root)) {
        static const char note[] = "frame23a output.\n"
                                   "This file keeps later runs from reading these sheets back in "
                                   "as input.\n";
        fs_write_file(marker, note, sizeof(note) - 1);
    }

    free(marker);
}

static int ensure_dir(const char *path, int dry_run) {
    if (dry_run) return 1;

    if (!fs_mkdir_p(path)) {
        fprintf(stderr, "error: cannot create directory: %s\n", path);
        return 0;
    }
    return 1;
}

int run_sheet(const cli_args_t *args, const tools_t *tools) {
    const char *tmpdir = make_tmpdir();
    if (!tmpdir) return 1;

    sheet_ctx_t ctx = {
        .tools = tools,
        .tmpdir = tmpdir,
        .width = args->width,
        .columns = args->columns,
        .count = args->count,
        .min_tile = args->min_tile,
        .per_page = args->per_page,
        .no_timestamps = args->no_timestamps,
        .no_names = args->no_names,
        .jobs = args->jobs,
        .gif = args->gif,
        .gif_frames = args->gif_frames,
        .gif_fps = args->gif_fps,
        .format = args->format,
        .quality = args->quality,
        .dry_run = args->dry_run,
        .verbose = args->verbose,
        .quiet = args->quiet,
    };

    int written = 0;
    int failed = 0;

    for (int p = 0; p < args->path_count; p++) {
        const char *input = args->paths[p];

        char *out_root = args->output ? fs_strdup(args->output)
                                      : run_default_output(input, "contact_sheets", args->up);
        if (!out_root) {
            failed++;
            continue;
        }

        /* NULL until the destination exists, which is exactly right: a folder
         * that is not there yet holds nothing to exclude. */
        char *skip = realpath(out_root, NULL);

        worklist_t w;
        worklist_init(&w);
        scan_collect(&w, input, args->recursive, skip);

        /* Say so rather than quietly leaving subfolder media out of the run. */
        if (!args->recursive && !args->quiet && fs_is_dir(input)) {
            int nested = scan_count_nested(input, skip);
            if (nested > 0) {
                fprintf(stderr, "note: %d media file%s in subfolders of %s %s not included; "
                                "pass -R to include %s\n",
                        nested, nested == 1 ? "" : "s", input, nested == 1 ? "was" : "were",
                        nested == 1 ? "it" : "them");
            }
        }

        if (w.videos.count == 0 && w.group_count == 0) {
            fprintf(stderr, "warning: no media found in %s\n", input);
            worklist_free(&w);
            free(out_root);
            free(skip);
            continue;
        }

        pathlist_sort(&w.videos);

        /* After the scan, so a run that finds nothing leaves no folder behind. */
        if (!args->output) mark_output(out_root, args->dry_run);

        char *video_dir = fs_path_join(out_root, "videos");
        char *image_dir = fs_path_join(out_root, "images");

        /* Separate name pools: videos/ and images/ are distinct directories,
         * so a video and an image sheet may share a stem without conflict. */
        pathlist_t used_videos;
        pathlist_t used_images;
        pathlist_init(&used_videos);
        pathlist_init(&used_images);

        if (w.videos.count > 0 && video_dir && ensure_dir(video_dir, args->dry_run)) {
            for (int i = 0; i < w.videos.count; i++) {
                char *raw = fs_stem_dup(w.videos.items[i]);
                char *stem = raw ? claim_stem(&used_videos, raw) : NULL;
                free(raw);

                char name[512];
                snprintf(name, sizeof(name), "%s.%s", stem ? stem : "sheet",
                         ctx.gif ? "gif" : sheet_ext(&ctx));
                char *out_path = stem ? fs_path_join(video_dir, name) : NULL;
                free(stem);

                if (!out_path) {
                    failed++;
                    continue;
                }

                if (sheet_video_build(&ctx, w.videos.items[i], out_path)) {
                    written++;
                } else {
                    failed++;
                }
                free(out_path);
            }
        }

        if (w.group_count > 0 && image_dir && ensure_dir(image_dir, args->dry_run)) {
            for (int i = 0; i < w.group_count; i++) {
                char *label = claim_stem(&used_images, w.groups[i].label);

                if (!sheet_image_build(&ctx, &w.groups[i], image_dir, label, &written)) failed++;
                free(label);
            }
        }

        pathlist_free(&used_videos);
        pathlist_free(&used_images);
        free(video_dir);
        free(image_dir);
        worklist_free(&w);
        free(out_root);
        free(skip);
    }

    if (!args->quiet) {
        fprintf(stderr, "%s %d sheet%s%s\n", args->dry_run ? "would write" : "wrote", written,
                written == 1 ? "" : "s", failed ? "" : "");
        if (failed) fprintf(stderr, "%d input%s failed\n", failed, failed == 1 ? "" : "s");
    }

    return failed ? 1 : 0;
}

int run_remove_metadata(const cli_args_t *args, const tools_t *tools) {
    const char *tmpdir = make_tmpdir();
    if (!tmpdir) return 1;

    strip_ctx_t ctx = {
        .tools = tools,
        .tmpdir = tmpdir,
        .in_place = args->in_place,
        .dry_run = args->dry_run,
        .verbose = args->verbose,
        .quiet = args->quiet,
    };

    int cleaned = 0;
    int skipped = 0;
    int failed = 0;

    for (int p = 0; p < args->path_count; p++) {
        const char *input = args->paths[p];

        char *out_root = NULL;
        if (!args->in_place) {
            out_root = args->output ? fs_strdup(args->output)
                                    : run_default_output(input, "cleaned", args->up);
            if (!out_root) {
                failed++;
                continue;
            }
            if (!ensure_dir(out_root, args->dry_run)) {
                free(out_root);
                failed++;
                continue;
            }
            if (!args->output) mark_output(out_root, args->dry_run);
        }

        /* Keeps a second run from reading back the copies the first one wrote
         * and scrubbing them into themselves. */
        char *skip = out_root ? realpath(out_root, NULL) : NULL;

        worklist_t w;
        worklist_init(&w);
        scan_collect(&w, input, args->recursive, skip);
        pathlist_sort(&w.videos);

        for (int i = 0; i < w.videos.count; i++) {
            switch (strip_file(&ctx, w.videos.items[i], out_root)) {
                case STRIP_OK: cleaned++; break;
                case STRIP_SKIPPED: skipped++; break;
                case STRIP_FAILED: failed++; break;
            }
        }

        for (int gi = 0; gi < w.group_count; gi++) {
            const image_group_t *g = &w.groups[gi];
            for (int i = 0; i < g->images.count; i++) {
                switch (strip_file(&ctx, g->images.items[i], out_root)) {
                    case STRIP_OK: cleaned++; break;
                    case STRIP_SKIPPED: skipped++; break;
                    case STRIP_FAILED: failed++; break;
                }
            }
        }

        worklist_free(&w);
        free(out_root);
        free(skip);
    }

    if (!args->quiet) {
        fprintf(stderr, "%s %d file%s\n", args->dry_run ? "would clean" : "cleaned", cleaned,
                cleaned == 1 ? "" : "s");
        if (skipped) fprintf(stderr, "%d skipped\n", skipped);
        if (failed) fprintf(stderr, "%d failed\n", failed);
    }

    return failed ? 1 : 0;
}

int run_check_deps(void) {
    /* Each dependency is probed on its own so one missing tool does not mask
     * the status of the others. */
    char *ffmpeg = proc_which("ffmpeg");
    char *ffprobe = proc_which("ffprobe");
    char *exiftool = proc_which("exiftool");
    char *font = tools_find_font(NULL);

    printf("ffmpeg    %s\n", ffmpeg ? ffmpeg : "MISSING");
    printf("ffprobe   %s\n", ffprobe ? ffprobe : "MISSING");
    printf("font      %s\n", font ? font : "MISSING");
    printf("exiftool  %s\n", exiftool ? exiftool : "not installed (optional)");

    int ok = ffmpeg && ffprobe && font;

    if (!ok) {
        printf("\nmissing required dependencies:\n");
        if (!ffmpeg || !ffprobe) printf("  ffmpeg (provides ffprobe): %s\n",
                                        tools_install_hint("ffmpeg"));
        if (!font) printf("  a TrueType font: %s\n", tools_install_hint("font"));
    }

    if (!exiftool) {
        printf("\nexiftool is only needed to scrub HEIC/TIFF/WebP metadata;\n");
        printf("JPEG, PNG and video are handled natively. To add it:\n");
        printf("  %s\n", tools_install_hint("exiftool"));
    }

    if (ok) printf("\nall required dependencies present\n");

    free(ffmpeg);
    free(ffprobe);
    free(exiftool);
    free(font);
    return ok ? 0 : 1;
}
