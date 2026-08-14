#ifndef FRAME23A_SCAN_H
#define FRAME23A_SCAN_H

typedef enum { MEDIA_VIDEO, MEDIA_IMAGE, MEDIA_OTHER } media_kind_t;

typedef struct {
    char **items;
    int count;
    int cap;
} pathlist_t;

void pathlist_init(pathlist_t *l);
void pathlist_free(pathlist_t *l);
int pathlist_push(pathlist_t *l, const char *path);
void pathlist_sort(pathlist_t *l);

/* Images sharing one output sheet: a whole folder, or a lone image file. */
typedef struct {
    char *label;
    char *source;
    pathlist_t images;
} image_group_t;

typedef struct {
    pathlist_t videos;
    image_group_t *groups;
    int group_count;
    int group_cap;
} worklist_t;

void worklist_init(worklist_t *w);
void worklist_free(worklist_t *w);

/*
 * Dropped in every destination frame23a picks for itself, and never in one the
 * user named with -o. A stamped folder is skipped by the walk, which is what
 * keeps a run over a parent from turning an earlier run's sheets into sheets of
 * sheets -- surviving a rename of the folder, unlike matching on its name.
 */
#define SCAN_OUTPUT_MARKER ".frame23a-output"

media_kind_t scan_classify(const char *path);

/*
 * `exclude` is a resolved directory the walk must not descend into, or NULL.
 * It is how the destination is kept out of its own input: with output written
 * inside the folder being read, a second run would otherwise find the first
 * run's sheets and make sheets of those.
 */
int scan_collect(worklist_t *w, const char *path, int recursive, const char *exclude);

/* Media sitting in subfolders that a flat scan would pass over, so the
 * omission can be reported rather than left silent. */
int scan_count_nested(const char *dir, const char *exclude);

#endif
