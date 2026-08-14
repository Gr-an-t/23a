#!/usr/bin/env bash
#
# End-to-end smoke tests. Fixtures are generated with ffmpeg's lavfi sources so
# no binary assets need to be committed. Run from anywhere:
#
#   frame23a/tests/smoke.sh [path-to-binary]
#
set -uo pipefail

BIN=${1:-$(cd "$(dirname "$0")/.." && pwd)/frame23a}
WORK=$(mktemp -d -t frame23a-smoke-XXXXXX)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; PASS=$((PASS + 1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }
note() { printf '\n\033[1m%s\033[0m\n' "$1"; }

check() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }

# Asserts a PNG exists and is at least `min_w` wide, which catches both a
# missing file and a degenerate one-pixel render.
assert_png() {
    local path=$1 min_w=$2 label=$3
    if [ ! -f "$path" ]; then bad "$label (missing: $path)"; return; fi

    local dims
    dims=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
           -of csv=p=0 "$path" 2>/dev/null)
    local w=${dims%%,*}

    if [ -z "$w" ]; then bad "$label (not a readable image)"; return; fi
    if [ "$w" -lt "$min_w" ]; then bad "$label (width $w < $min_w)"; return; fi
    ok "$label ($dims)"
}

[ -x "$BIN" ] || { echo "binary not found or not executable: $BIN" >&2; exit 1; }
echo "testing $BIN"
echo "workdir  $WORK"

note "dependencies"
"$BIN" check-deps >/dev/null 2>&1
check $? "check-deps reports all present"

note "fixtures"
mkdir -p "$WORK/media" "$WORK/photos"
ffmpeg -hide_banner -v error -f lavfi -i testsrc=size=1280x720:rate=30:duration=120 \
    -f lavfi -i sine=frequency=440:duration=120 \
    -c:v libx264 -preset ultrafast -c:a aac -pix_fmt yuv420p -y "$WORK/media/clip.mp4"
check $? "generated 2-minute video"

ffmpeg -hide_banner -v error -f lavfi -i testsrc=size=640x480:rate=25:duration=5 \
    -pix_fmt yuv420p -y "$WORK/media/short.mp4"
check $? "generated 5-second video"

for i in $(seq 1 14); do
    if [ $((i % 3)) -eq 0 ]; then size=600x900; else size=1200x800; fi
    ffmpeg -hide_banner -v error -f lavfi -i "testsrc=size=$size:rate=1:duration=1" \
        -frames:v 1 -y "$WORK/photos/$(printf 'p_%02d.jpg' "$i")"
done
check $? "generated 14 mixed-orientation photos"

note "video sheets"
"$BIN" -q -o "$WORK/out" "$WORK/media" 2>/dev/null
check $? "sheet run exits 0"
assert_png "$WORK/out/videos/clip.png" 800 "clip.png rendered"
assert_png "$WORK/out/videos/short.png" 800 "short.png rendered"

note "default output location (inside the input's own directory)"
"$BIN" -q "$WORK/media/short.mp4" >/dev/null 2>&1
assert_png "$WORK/media/contact_sheets/videos/short.png" 800 "auto-created contact_sheets/"

[ ! -d "$WORK/contact_sheets" ]
check $? "nothing written to the parent the user never named"

# --up is the old behaviour, kept for anyone who wants sheets out of the tree.
"$BIN" -q --up "$WORK/media/short.mp4" >/dev/null 2>&1
assert_png "$WORK/contact_sheets/videos/short.png" 800 "--up writes one level above"

# The destination now lives inside the folder being read, so a second run must
# not find the first run's sheets and make sheets of those.
before=$(find "$WORK/media/contact_sheets" -name '*.png' | wc -l)
"$BIN" -q "$WORK/media" >/dev/null 2>&1
"$BIN" -q "$WORK/media" >/dev/null 2>&1
after=$(find "$WORK/media/contact_sheets" -name '*.png' | wc -l)
[ "$after" -ge "$before" ] && [ ! -f "$WORK/media/contact_sheets/images/contact_sheets.png" ] \
    && [ ! -f "$WORK/media/contact_sheets/images/videos.png" ]
check $? "repeat runs converge instead of making sheets of sheets ($before then $after)"

# A run over a parent must skip what an earlier run wrote into a child, which
# name matching would miss after a rename -- hence the stamp file.
mkdir -p "$WORK/nest/shoot"
cp "$WORK/photos/p_01.jpg" "$WORK/photos/p_02.jpg" "$WORK/nest/shoot/"
"$BIN" -q "$WORK/nest/shoot" >/dev/null 2>&1
mv "$WORK/nest/shoot/contact_sheets" "$WORK/nest/shoot/renamed_sheets"
"$BIN" -q "$WORK/nest" >/dev/null 2>&1
[ ! -f "$WORK/nest/contact_sheets/images/renamed_sheets.png" ]
check $? "a child's output folder is skipped even after being renamed"

# The stamp goes only in folders frame23a chose. Stamping a folder the user
# named would quietly make it invisible to every later run.
"$BIN" -q -o "$WORK/out_stamp" "$WORK/photos" 2>/dev/null
[ ! -f "$WORK/out_stamp/.frame23a-output" ]
check $? "an explicit -o destination is left unstamped"

"$BIN" --up -o "$WORK/out_stamp" "$WORK/photos" >/dev/null 2>&1
[ $? -eq 2 ]
check $? "--up with -o is refused rather than silently ignored"

"$BIN" --up remove-metadata --in-place "$WORK/media/short.mp4" >/dev/null 2>&1
[ $? -eq 2 ]
check $? "--up with --in-place is refused"

note "animated video sheets"
"$BIN" -q --gif -o "$WORK/out_gif" "$WORK/media" 2>/dev/null
check $? "--gif run exits 0"

# An animated sheet must be a real multi-frame GIF, not a still renamed, and
# must be the same grid as the PNG it replaces.
gif_frames() {
    ffprobe -v error -select_streams v:0 -count_frames -show_entries stream=nb_read_frames \
        -of csv=p=0 "$1" 2>/dev/null
}

for f in clip short; do
    [ -f "$WORK/out_gif/videos/$f.gif" ]
    check $? "$f.gif written with a .gif extension"

    n=$(gif_frames "$WORK/out_gif/videos/$f.gif")
    [ "${n:-0}" -eq 10 ]
    check $? "$f.gif holds the default 10-frame loop (got ${n:-none})"
done

[ ! -f "$WORK/out_gif/videos/clip.png" ]
check $? "--gif does not also leave a PNG behind"

png_dims=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 \
           "$WORK/out/videos/clip.png")
gif_dims=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 \
           "$WORK/out_gif/videos/clip.gif")
[ "$png_dims" = "$gif_dims" ]
check $? "animated sheet is the same grid as the still ($gif_dims vs $png_dims)"

# The whole point is that the tiles move: identical frames mean the loop is
# sampling the same instant every time.
uniq_frames=$(ffmpeg -hide_banner -v error -i "$WORK/out_gif/videos/clip.gif" \
              -f framemd5 -y /dev/stdout 2>/dev/null | grep -v '^#' | awk '{print $NF}' \
              | sort -u | wc -l)
[ "${uniq_frames:-0}" -ge 9 ]
check $? "every frame of the loop differs (got ${uniq_frames:-0} distinct of 10)"

"$BIN" -q --gif-frames 3 --gif-fps 5 -o "$WORK/out_gif_n" "$WORK/media/short.mp4" 2>/dev/null
n=$(gif_frames "$WORK/out_gif_n/videos/short.gif")
[ "${n:-0}" -eq 3 ]
check $? "--gif-frames implies --gif and is honoured (got ${n:-none})"

rate=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 \
       "$WORK/out_gif_n/videos/short.gif")
[ "$rate" = "5/1" ]
check $? "--gif-fps sets the playback rate (got ${rate:-none})"

# A clip shorter than one loop runs out of source part way through; the tail is
# held rather than dropping the tile and reshuffling the grid.
ffmpeg -hide_banner -v error -f lavfi -i testsrc=size=320x240:rate=30:duration=0.4 \
    -pix_fmt yuv420p -y "$WORK/media/tiny.mp4"
"$BIN" -q --gif -o "$WORK/out_gif_tiny" "$WORK/media/tiny.mp4" 2>/dev/null
n=$(gif_frames "$WORK/out_gif_tiny/videos/tiny.gif")
[ "${n:-0}" -eq 10 ]
check $? "clip shorter than the loop still yields a full loop (got ${n:-none})"

"$BIN" --gif remove-metadata "$WORK/media/short.mp4" >/dev/null 2>&1
[ $? -eq 2 ]
check $? "--gif on remove-metadata is refused"

"$BIN" --gif-frames 1 "$WORK/media/short.mp4" >/dev/null 2>&1
[ $? -eq 2 ]
check $? "--gif-frames 1 rejected (a loop needs two)"

note "image sheets"
"$BIN" -q -o "$WORK/out_img" "$WORK/photos" 2>/dev/null
check $? "image sheet run exits 0"
assert_png "$WORK/out_img/images/photos.png" 800 "folder sheet rendered"

"$BIN" -q --per-page 5 -o "$WORK/out_page" "$WORK/photos" 2>/dev/null
pages=$(find "$WORK/out_page/images" -name 'photos_*.png' 2>/dev/null | wc -l)
[ "$pages" -eq 3 ]
check $? "14 photos at 5/page produce 3 sheets (got $pages)"

note "filenames are printed under each image"
# The caption band is extra tile height, so a captioned sheet is taller than the
# same sheet without captions -- and the picture is the same size in both.
h_named=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 \
          "$WORK/out_img/images/photos.png")
"$BIN" -q --no-names -o "$WORK/out_noname" "$WORK/photos" 2>/dev/null
h_plain=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 \
          "$WORK/out_noname/images/photos.png")
[ -n "$h_named" ] && [ -n "$h_plain" ] && [ "$h_named" -gt "$h_plain" ]
check $? "captions add height rather than covering the picture ($h_named > $h_plain)"

# Pure black tiles on a dark background: any bright pixel in the grid area is
# caption text, so peak luma below the header separates drawn from not drawn.
mkdir -p "$WORK/blackimg"
for i in $(seq 1 6); do
    ffmpeg -hide_banner -v error -f lavfi -i color=c=black:s=800x600 \
        -frames:v 1 -y "$WORK/blackimg/shot_$(printf '%02d' "$i").jpg"
done

grid_ymax() {
    ffprobe -v error -f lavfi -i "movie=$1,crop=iw:ih/3:0:ih*2/3,signalstats" \
        -show_entries frame_tags=lavfi.signalstats.YMAX -of csv=p=0 2>/dev/null | head -1
}

"$BIN" -q -o "$WORK/out_cap" "$WORK/blackimg" 2>/dev/null
"$BIN" -q --no-names -o "$WORK/out_cap_off" "$WORK/blackimg" 2>/dev/null

ymax_on=$(grid_ymax "$WORK/out_cap/images/blackimg.png")
ymax_off=$(grid_ymax "$WORK/out_cap_off/images/blackimg.png")

[ "${ymax_on:-0}" -gt 150 ]
check $? "text is drawn in the caption band (YMAX=${ymax_on:-none}, want >150)"

[ "${ymax_off:-255}" -lt 60 ]
check $? "--no-names leaves no text behind (YMAX=${ymax_off:-none}, want <60)"

# drawtext reads the name from a file precisely so these cannot break the
# filtergraph; inline text= would choke on every one of them.
mkdir -p "$WORK/capnasty"
cp "$WORK/photos/p_01.jpg" "$WORK/capnasty/wei'rd:na%me [2].jpg"
cp "$WORK/photos/p_02.jpg" "$WORK/capnasty/back\\slash,semi;colon.jpg"
cp "$WORK/photos/p_03.jpg" \
   "$WORK/capnasty/a-really-quite-extremely-long-filename-that-cannot-fit-under-one-tile-2025-08-14.jpg"
"$BIN" -q -o "$WORK/out_capnasty" "$WORK/capnasty" 2>/dev/null
assert_png "$WORK/out_capnasty/images/capnasty.png" 400 "hostile and over-long names caption cleanly"

# Captions eat vertical room, so pagination has to count them or a page runs
# past the height ceiling it exists to enforce.
"$BIN" -q -m 600 -o "$WORK/out_captall" "$WORK/photos" 2>/dev/null
tall=0
for f in "$WORK/out_captall"/images/*.png; do
    h=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 "$f")
    [ "${h:-0}" -le 3600 ] || tall=$((tall + 1))
done
[ "$tall" -eq 0 ]
check $? "captioned pages stay within the height cap ($tall over)"

note "output format"
codec_of() {
    ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$1" 2>/dev/null
}

[ -f "$WORK/out_img/images/photos.png" ] && [ "$(codec_of "$WORK/out_img/images/photos.png")" = png ]
check $? "png is still the default"

"$BIN" -q --format jpg -o "$WORK/out_jpg" "$WORK/photos" 2>/dev/null
[ "$(codec_of "$WORK/out_jpg/images/photos.jpg")" = mjpeg ]
check $? "--format jpg writes a real JPEG named .jpg"

# jpg and jpeg are one encoder; the extension is whichever spelling was asked for.
"$BIN" -q --format JPEG -o "$WORK/out_jpeg" "$WORK/photos" 2>/dev/null
[ "$(codec_of "$WORK/out_jpeg/images/photos.jpeg")" = mjpeg ]
check $? "--format JPEG is case-insensitive and writes .jpeg"

# Full chroma: subsampling would blur the captions and header text.
pf=$(ffprobe -v error -select_streams v:0 -show_entries stream=pix_fmt -of csv=p=0 \
     "$WORK/out_jpg/images/photos.jpg")
[ "$pf" = yuvj444p ]
check $? "JPEG keeps full chroma resolution (got ${pf:-none})"

"$BIN" -q --format jpg -o "$WORK/out_vidjpg" "$WORK/media/short.mp4" 2>/dev/null
[ "$(codec_of "$WORK/out_vidjpg/videos/short.jpg")" = mjpeg ]
check $? "video sheets honour the format too"

"$BIN" -q --format jpg --per-page 5 -o "$WORK/out_jpgpage" "$WORK/photos" 2>/dev/null
pages=$(find "$WORK/out_jpgpage/images" -name 'photos_*.jpg' 2>/dev/null | wc -l)
[ "$pages" -eq 3 ]
check $? "paginated names carry the format (got $pages)"

for q in 100 60; do
    "$BIN" -q --format jpg --quality $q -o "$WORK/out_q$q" "$WORK/photos" 2>/dev/null
done
q100=$(stat -c%s "$WORK/out_q100/images/photos.jpg" 2>/dev/null || echo 0)
q60=$(stat -c%s "$WORK/out_q60/images/photos.jpg" 2>/dev/null || echo 0)
[ "$q60" -gt 0 ] && [ "$q60" -lt "$q100" ]
check $? "--quality changes the size in the right direction ($q60 < $q100)"

# The point of the feature. Asserted on noisy photo-like content, because
# synthetic bar patterns are PNG's best case and JPEG's worst -- on those, jpg
# comes out *larger*, which would make this test lie either way it was written.
mkdir -p "$WORK/grainy"
for i in 1 2 3 4; do
    ffmpeg -hide_banner -v error -f lavfi -i "mandelbrot=size=1000x750:start_scale=$((i + 3))" \
        -vf "noise=alls=24:allf=t" -frames:v 1 -y "$WORK/grainy/g_$i.jpg" 2>/dev/null
done
"$BIN" -q -o "$WORK/grainy_png" "$WORK/grainy" 2>/dev/null
"$BIN" -q --format jpg -o "$WORK/grainy_jpg" "$WORK/grainy" 2>/dev/null
gp=$(stat -c%s "$WORK/grainy_png/images/grainy.png" 2>/dev/null || echo 0)
gj=$(stat -c%s "$WORK/grainy_jpg/images/grainy.jpg" 2>/dev/null || echo 1)
[ "$gp" -gt 0 ] && [ "$gj" -lt $((gp / 2)) ]
check $? "a photographic sheet is far smaller as jpg ($gj vs $gp)"

# Video sheets stay GIF under --gif while image sheets follow --format, so the
# PNG steps on the way to a GIF must not be handed a JPEG quality setting.
mkdir -p "$WORK/mixfmt"
cp "$WORK/media/short.mp4" "$WORK/photos/p_01.jpg" "$WORK/photos/p_02.jpg" "$WORK/mixfmt/"
"$BIN" -q --gif --format jpg -o "$WORK/out_mixfmt" "$WORK/mixfmt" 2>/dev/null
n=$(gif_frames "$WORK/out_mixfmt/videos/short.gif")
[ "${n:-0}" -eq 10 ] && [ "$(codec_of "$WORK/out_mixfmt/images/mixfmt.jpg")" = mjpeg ]
check $? "--gif and --format jpg coexist (gif ${n:-none} frames, images jpg)"

note "format argument validation"
"$BIN" --format bmp "$WORK/photos" >/dev/null 2>&1
[ $? -eq 2 ]
check $? "unknown --format rejected"

"$BIN" --quality 80 "$WORK/photos" >/dev/null 2>&1
[ $? -eq 2 ]
check $? "--quality on lossless png is refused rather than ignored"

"$BIN" --format jpg --quality 101 "$WORK/photos" >/dev/null 2>&1
[ $? -eq 2 ]
check $? "--quality above 100 rejected"

"$BIN" --format jpg remove-metadata "$WORK/photos" >/dev/null 2>&1
[ $? -eq 2 ]
check $? "--format on remove-metadata is refused"

note "single image file"
"$BIN" -q -o "$WORK/out_solo" "$WORK/photos/p_01.jpg" 2>/dev/null
assert_png "$WORK/out_solo/images/p_01.png" 200 "solo image sheet rendered"

note "frame spread covers the whole file, not just the opening"
# testsrc renders a frame counter, so a sheet drawn only from the first seconds
# would be visually identical every run. Instead assert on frame count control.
"$BIN" -q -n 6 -o "$WORK/out_n" "$WORK/media/clip.mp4" 2>/dev/null
assert_png "$WORK/out_n/videos/clip.png" 800 "-n 6 honoured"

h6=$("$BIN" --dry-run -n 6 "$WORK/media/clip.mp4" 2>/dev/null | grep -c '6 frames')
[ "$h6" -eq 1 ]
check $? "--dry-run reports the requested frame count"

note "job pool"
# The default is now one job per core rather than a fixed 4, so the pool has to
# behave identically however wide it is: same frames, same order, same bytes.
# Byte equality also guards the reap-then-renumber step, where a dropped or
# misordered frame would otherwise pass unnoticed.
for j in 1 3 16; do
    "$BIN" -q -n 9 -j $j -o "$WORK/out_j$j" "$WORK/media/clip.mp4" 2>/dev/null
done
assert_png "$WORK/out_j1/videos/clip.png" 800 "-j 1 runs the pool serially"
variants=$(md5sum "$WORK/out_j1/videos/clip.png" "$WORK/out_j3/videos/clip.png" \
           "$WORK/out_j16/videos/clip.png" 2>/dev/null | awk '{print $1}' | sort -u | wc -l)
[ "$variants" -eq 1 ]
check $? "sheets are byte-identical at -j 1, 3 and 16 ($variants distinct)"

note "layout controls"
# Widths are read from whichever sheet the run produced, since narrow layouts
# legitimately paginate and drop the unsuffixed name.
sheet_width() {
    local f
    f=$(find "$1" -name '*.png' | sort | head -1)
    [ -n "$f" ] || { echo ""; return; }
    ffprobe -v error -select_streams v:0 -show_entries stream=width -of csv=p=0 "$f"
}

w1=$(sheet_width "$WORK/out_img/images")

# -c changes tile size, not sheet width (the sheet always fills the target
# width), so the column count is what to assert on.
cols=$("$BIN" --dry-run -c 2 "$WORK/photos" 2>/dev/null | grep -o '[0-9]* cols' | head -1)
[ "$cols" = "2 cols" ]
check $? "-c 2 forces two columns (got '${cols:-none}')"

defcols=$("$BIN" --dry-run "$WORK/photos" 2>/dev/null | grep -o '[0-9]* cols' | head -1)
[ -n "$defcols" ] && [ "$defcols" != "2 cols" ]
check $? "default column count is derived, not fixed (got '${defcols:-none}')"

# A tile floor must widen the sheet rather than shrink tiles below it.
"$BIN" -q -m 500 -o "$WORK/out_m" "$WORK/photos" 2>/dev/null
w3=$(sheet_width "$WORK/out_m/images")
[ -n "$w3" ] && [ "$w3" -gt "$w1" ]
check $? "-m 500 grows the sheet to keep tiles legible ($w3 > $w1)"

note "hostile filenames"
mkdir -p "$WORK/nasty"
cp "$WORK/media/short.mp4" "$WORK/nasty/wei'rd:na%me [2] test.mp4"
"$BIN" -q -o "$WORK/out_nasty" "$WORK/nasty" 2>/dev/null
assert_png "$WORK/out_nasty/videos/wei'rd:na%me [2] test.png" 800 "quotes/colons/percent survive"

note "damaged input does not abort the run"
mkdir -p "$WORK/mixed"
cp "$WORK/media/short.mp4" "$WORK/mixed/good.mp4"
: > "$WORK/mixed/empty.mp4"
head -c 4096 /dev/urandom > "$WORK/mixed/garbage.mp4"
"$BIN" -o "$WORK/out_mixed" "$WORK/mixed" >/dev/null 2>&1
assert_png "$WORK/out_mixed/videos/good.png" 800 "good file still processed alongside corrupt ones"

note "empty folder"
mkdir -p "$WORK/empty"
"$BIN" -o "$WORK/out_empty" "$WORK/empty" >/dev/null 2>&1
check $? "empty folder exits 0 with a warning"

note "recursion is the default; --flat opts out"
mkdir -p "$WORK/tree/a" "$WORK/tree/b"
cp "$WORK/photos/p_01.jpg" "$WORK/tree/a/"
cp "$WORK/photos/p_02.jpg" "$WORK/tree/b/"

"$BIN" -q -o "$WORK/out_rec" "$WORK/tree" 2>/dev/null
n=$(find "$WORK/out_rec/images" -name '*.png' 2>/dev/null | wc -l)
[ "$n" -eq 2 ]
check $? "bare run reaches pictures in subfolders (got $n)"

"$BIN" -q --flat -o "$WORK/out_flat" "$WORK/tree" >/dev/null 2>&1
[ ! -d "$WORK/out_flat/images" ]
check $? "--flat stays in the named folder"

# -R predates the default flip and must keep working in existing commands.
"$BIN" -q -R -o "$WORK/out_r" "$WORK/tree" 2>/dev/null
n=$(find "$WORK/out_r/images" -name '*.png' 2>/dev/null | wc -l)
[ "$n" -eq 2 ]
check $? "-R still accepted (got $n)"

msg=$("$BIN" --flat --dry-run "$WORK/tree" 2>&1 | grep -c 'subfolders')
[ "$msg" -ge 1 ]
check $? "--flat reports what it passed over"

note "mixed alpha and non-alpha images all reach the sheet"
# Regression: tiles from images with alpha come out rgba while the rest are
# rgb24, and a pixel-format change part-way through the sequence used to make
# ffmpeg reinitialise the filtergraph, flushing the tile filter early and
# truncating the sheet to however many tiles preceded the change.
mkdir -p "$WORK/alpha"
for i in $(seq 1 12); do
    n=$(printf '%02d' "$i")
    if [ $((i % 2)) -eq 0 ]; then
        # rgba source -> rgba tile
        ffmpeg -hide_banner -v error -f lavfi -i color=c=white:s=400x300 \
            -frames:v 1 -pix_fmt rgba -y "$WORK/alpha/a_$n.png"
    else
        # rgb source -> rgb24 tile
        ffmpeg -hide_banner -v error -f lavfi -i color=c=white:s=400x300 \
            -frames:v 1 -y "$WORK/alpha/a_$n.jpg"
    fi
done

"$BIN" -q -o "$WORK/out_alpha" "$WORK/alpha" 2>/dev/null
sheet="$WORK/out_alpha/images/alpha.png"
assert_png "$sheet" 400 "mixed-format sheet rendered"

# Every tile is white, so a full grid is bright; a truncated one is mostly
# dark background. Measured with ffprobe so no ImageMagick is needed.
yavg=$(ffprobe -v error -f lavfi -i "movie=$sheet,signalstats" \
       -show_entries frame_tags=lavfi.signalstats.YAVG -of csv=p=0 2>/dev/null | head -1)
awk "BEGIN{exit !(${yavg:-0} > 120)}"
check $? "grid is not truncated at the first format change (YAVG=${yavg:-none}, want >120)"

note "unreadable images are never silently dropped"
mkdir -p "$WORK/mixedimg"
cp "$WORK/photos/p_01.jpg" "$WORK/photos/p_02.jpg" "$WORK/photos/p_03.jpg" "$WORK/mixedimg/"
for i in 1 2 3 4 5; do head -c 512 /dev/urandom > "$WORK/mixedimg/broken_$i.heic"; done

# -q on purpose: an incomplete sheet must be reported even when quietened.
out=$("$BIN" -q -o "$WORK/out_broken" "$WORK/mixedimg" 2>&1)
grep -q 'could not be read' <<<"$out"
check $? "quiet run still warns about unreadable images"

grep -qE '5 of 8' <<<"$out"
check $? "warning names how many of how many (got: ${out:-none})"

assert_png "$WORK/out_broken/images/mixedimg.png" 200 "sheet still produced from the readable ones"

note "remove-metadata: video"
ffmpeg -hide_banner -v error -i "$WORK/media/short.mp4" -c copy \
    -metadata title="Private Clip" -metadata comment="filmed at 123 Main St" \
    -metadata artist="Somebody" -y "$WORK/media/tagged.mp4"

"$BIN" -q remove-metadata -o "$WORK/clean" "$WORK/media/tagged.mp4" 2>/dev/null
check $? "remove-metadata exits 0"

tags=$(ffprobe -v error -show_entries format_tags -of default "$WORK/clean/tagged.mp4" 2>/dev/null)
! grep -qiE 'title|artist|comment|encoder' <<<"$tags"
check $? "video identifying tags removed"

dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$WORK/clean/tagged.mp4")
[ -n "$dur" ] && [ "${dur%%.*}" -eq 5 ]
check $? "video duration preserved (${dur:-none})"

res=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 \
      "$WORK/clean/tagged.mp4")
[ "$res" = "640,480" ]
check $? "video resolution preserved ($res)"

note "remove-metadata: PNG"
ffmpeg -hide_banner -v error -f lavfi -i testsrc=size=320x240:rate=1:duration=1 \
    -frames:v 1 -metadata comment="owner grant, GPS 37.77,-122.41" -y "$WORK/media/tagged.png"

"$BIN" -q remove-metadata -o "$WORK/clean" "$WORK/media/tagged.png" 2>/dev/null
! strings -a "$WORK/clean/tagged.png" 2>/dev/null | grep -qiE 'owner|GPS|37\.77'
check $? "PNG text metadata removed"

png_res=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 \
          "$WORK/clean/tagged.png")
[ "$png_res" = "320,240" ]
check $? "PNG resolution preserved ($png_res)"

note "remove-metadata: default output location"
mkdir -p "$WORK/rmdefault"
cp "$WORK/media/tagged.mp4" "$WORK/rmdefault/"
"$BIN" -q remove-metadata "$WORK/rmdefault" 2>/dev/null
[ -f "$WORK/rmdefault/cleaned/tagged.mp4" ]
check $? "cleaned/ lands inside the input folder"

# Without the stamp a second run would read cleaned/ back in and scrub the
# copies on top of themselves.
"$BIN" -q remove-metadata "$WORK/rmdefault" 2>/dev/null
n=$(find "$WORK/rmdefault/cleaned" -name '*.mp4' | wc -l)
[ "$n" -eq 1 ]
check $? "a second run does not re-clean its own output (got $n)"

"$BIN" -q remove-metadata --up "$WORK/rmdefault" 2>/dev/null
[ -f "$WORK/cleaned/tagged.mp4" ]
check $? "--up applies to remove-metadata too"

note "remove-metadata: --in-place keeps the file usable"
cp "$WORK/media/tagged.mp4" "$WORK/inplace.mp4"
"$BIN" -q remove-metadata --in-place "$WORK/inplace.mp4" 2>/dev/null
ffprobe -v error -show_entries format=duration -of csv=p=0 "$WORK/inplace.mp4" >/dev/null 2>&1
check $? "in-place result still decodes"

leftovers=$(find "$(dirname "$WORK/inplace.mp4")" -maxdepth 1 -name '.frame23a-*' | wc -l)
[ "$leftovers" -eq 0 ]
check $? "no temp files left behind"

note "bare invocation defaults to the current directory"
mkdir -p "$WORK/cwd/shoot"
cp "$WORK/media/short.mp4" "$WORK/photos/p_01.jpg" "$WORK/photos/p_02.jpg" "$WORK/cwd/shoot/"
(cd "$WORK/cwd/shoot" && "$BIN" -q >/dev/null 2>&1)
assert_png "$WORK/cwd/shoot/contact_sheets/videos/short.png" 800 "bare run processes cwd"

# basename(".") would name this "..png"; the folder's real name is required.
assert_png "$WORK/cwd/shoot/contact_sheets/images/shoot.png" 200 \
    "folder sheet named after the real folder"

rm -rf "$WORK/cwd/shoot/contact_sheets"
(cd "$WORK/cwd/shoot" && "$BIN" -q ./ >/dev/null 2>&1)
assert_png "$WORK/cwd/shoot/contact_sheets/images/shoot.png" 200 \
    "trailing slash resolves the same"

# The bare form is the one people type most, so --up has to work from it too.
rm -rf "$WORK/cwd/shoot/contact_sheets"
(cd "$WORK/cwd/shoot" && "$BIN" -q --up >/dev/null 2>&1)
assert_png "$WORK/cwd/contact_sheets/images/shoot.png" 200 "bare --up writes to the parent"

# An in-place scrub of everything around you is irreversible, so it must not
# be reachable by typing nothing.
(cd "$WORK/cwd/shoot" && "$BIN" remove-metadata --in-place >/dev/null 2>&1)
[ $? -eq 2 ]
check $? "bare --in-place is refused"

note "argument validation"

"$BIN" --bogus-flag foo >/dev/null 2>&1
[ $? -eq 2 ]
check $? "unknown flag exits 2"

"$BIN" -n abc "$WORK/media/short.mp4" >/dev/null 2>&1
[ $? -eq 2 ]
check $? "non-numeric --count rejected"

"$BIN" --version >/dev/null 2>&1
check $? "--version exits 0"

printf '\n\033[1m%d passed, %d failed\033[0m\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
