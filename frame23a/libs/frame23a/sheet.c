#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "frame23a/fsutil.h"
#include "frame23a/sheet.h"

char *sheet_filter_escape(const char *s) {
    strbuf_t sb;
    strbuf_init(&sb);

    for (const char *p = s; *p; p++) {
        if (strchr("\\':[],;", *p)) strbuf_puts(&sb, "\\");
        strbuf_append(&sb, p, 1);
    }

    return sb.data ? sb.data : fs_strdup("");
}

const char *sheet_ext(const sheet_ctx_t *ctx) {
    switch (ctx->format) {
        case SHEET_FMT_JPG: return "jpg";
        case SHEET_FMT_JPEG: return "jpeg";
        case SHEET_FMT_PNG: break;
    }
    return "png";
}

/*
 * ffmpeg's mjpeg quality scale runs 2 (best) to 31 (worst), which is a strange
 * thing to ask a user for, so --quality is the familiar 1..100 and is mapped
 * here. Chroma needs no flag: the encoder already picks yuvj444p for rgb24
 * input, and subsampling would blur the captions and header text.
 */
static int jpeg_qscale(int quality) {
    if (quality < 1) quality = SHEET_JPEG_QUALITY;
    if (quality > 100) quality = 100;

    return 2 + ((100 - quality) * 29 + 49) / 99;
}

/*
 * Keyed off the destination's own extension rather than ctx->format, because
 * ffmpeg picks its encoder that way too. Intermediates on the way to a GIF are
 * PNGs regardless of what the run was asked to produce, and this cannot hand
 * them a JPEG setting. `qbuf` must outlive the argv, which borrows it.
 */
static void add_format_opts(const sheet_ctx_t *ctx, argv_t *a, const char *out_path, char *qbuf,
                            size_t qn) {
    const char *ext = fs_ext(out_path);
    if (strcasecmp(ext, "jpg") != 0 && strcasecmp(ext, "jpeg") != 0) return;

    snprintf(qbuf, qn, "%d", jpeg_qscale(ctx->quality));
    argv_add(a, "-q:v");
    argv_add(a, qbuf);
}

int sheet_run_ffmpeg(const sheet_ctx_t *ctx, argv_t *a, const char *what) {
    if (ctx->verbose) {
        char *line = proc_argv_display(a);
        fprintf(stderr, "  $ %s\n", line);
        free(line);
    }

    proc_result_t res;
    int ok = proc_run_argv(a, PROC_CAPTURE_ERR, &res);

    if (!ok && !ctx->quiet) {
        fprintf(stderr, "error: ffmpeg failed (%s)\n", what);
        if (res.err && *res.err) {
            /* ffmpeg's own diagnostic is far more useful than an exit code. */
            fprintf(stderr, "%s", res.err);
        }
    }

    proc_result_free(&res);
    return ok;
}

int sheet_render_header(const sheet_ctx_t *ctx, const textbuf_t *tb, int width,
                        const char *out_png, int *out_height) {
    header_t h = layout_header(tb->lines, width);

    char *textpath = fs_path_join(ctx->tmpdir, "header.txt");
    if (!textpath) return 0;

    if (!textbuf_write(tb, textpath)) {
        fprintf(stderr, "error: cannot write header text: %s\n", textpath);
        free(textpath);
        return 0;
    }

    char *esc_font = sheet_filter_escape(ctx->tools->font);
    char *esc_text = sheet_filter_escape(textpath);

    char size[64];
    snprintf(size, sizeof(size), "color=c=" SHEET_BG ":s=%dx%d", width, h.height);

    char filter[2048];
    snprintf(filter, sizeof(filter),
             "drawtext=fontfile=%s:textfile=%s:expansion=none"
             ":x=%d:y=%d:fontsize=%d:fontcolor=" SHEET_FG ":line_spacing=%d",
             esc_font, esc_text, h.pad_x, h.pad_y, h.font_size, h.line_spacing);

    argv_t a;
    argv_reset(&a);
    argv_add(&a, ctx->tools->ffmpeg);
    argv_add(&a, "-hide_banner");
    argv_add(&a, "-v");
    argv_add(&a, "error");
    argv_add(&a, "-nostdin");
    argv_add(&a, "-f");
    argv_add(&a, "lavfi");
    argv_add(&a, "-i");
    argv_add(&a, size);
    argv_add(&a, "-vf");
    argv_add(&a, filter);
    argv_add(&a, "-frames:v");
    argv_add(&a, "1");
    argv_add(&a, "-y");
    argv_add(&a, out_png);

    int ok = sheet_run_ffmpeg(ctx, &a, "render header");

    if (ok && out_height) *out_height = h.height;

    free(esc_font);
    free(esc_text);
    free(textpath);
    return ok;
}

/*
 * The last step of every sheet, and so the only place the output format is
 * applied. Everything upstream of it stays lossless PNG: quantising the tiles
 * and then quantising the sheet made of them would show.
 */
int sheet_stack(const sheet_ctx_t *ctx, const char *top_png, const char *bottom_png,
                const char *out_path) {
    char qbuf[16];

    argv_t a;
    argv_reset(&a);
    argv_add(&a, ctx->tools->ffmpeg);
    argv_add(&a, "-hide_banner");
    argv_add(&a, "-v");
    argv_add(&a, "error");
    argv_add(&a, "-nostdin");
    argv_add(&a, "-i");
    argv_add(&a, top_png);
    argv_add(&a, "-i");
    argv_add(&a, bottom_png);
    argv_add(&a, "-filter_complex");
    argv_add(&a, "vstack=inputs=2");
    argv_add(&a, "-frames:v");
    argv_add(&a, "1");
    add_format_opts(ctx, &a, out_path, qbuf, sizeof(qbuf));
    argv_add(&a, "-y");
    argv_add(&a, out_path);

    return sheet_run_ffmpeg(ctx, &a, "compose sheet");
}
