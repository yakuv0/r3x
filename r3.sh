#!/bin/bash
# r3x - frame drag.

[ "$#" -ge 1 ] || {
    echo "Usage: $0 input-video [fs] [mb | mb=N] [mbj] [fps=N] [n=N] [k=N] [an | an=FILE] [dev]" >&2
    echo "	fs   : frame skip" >&2
    echo "	mb   : motion blur (default 3)" >&2
    echo "	mb=  : motion blur values 2-16" >&2
    echo "	mbj  : motion blur key frame segment concatenation transitions" >&2
    echo "	fps  : frame rate per second" >&2
    echo "	n,k  : drag values (every n frames drag k frame)" >&2
    echo "	an   : no audio" >&2
    echo "	an=  : audio new (/path/to/audio.file)" >&2
    echo "	dev  : development" >&2
    exit 1
}

in=$1; shift
mode=; blur=0; dev=0; join=0; fps=; blk=; off=; ublk=; uoff=
audio=src; aext=

for opt in "$@"; do
    case $opt in
        fs) mode=fs ;;
        mb) blur=3 ;;
        mb=*) blur=${opt#mb=} ;;
        mbj) join=1 ;;
        fps=*) fps=${opt#fps=} ;;
        n=*) blk=${opt#n=}; ublk=1 ;;
        k=*) off=${opt#k=}; uoff=1 ;;
        an) audio=none ;;
        an=*) audio=ext; aext=${opt#an=} ;;
        dev) dev=1 ;;
        *) echo "Unknown option: $opt" >&2; exit 1 ;;
    esac
done

case $blur in ''|*[!0-9]*) echo "Invalid mb value." >&2; exit 1 ;; esac
[ "$blur" -le 16 ] || { echo "mb must be 16 or less." >&2; exit 1; }

case $in in /*) ;; *) in=$PWD/$in ;; esac
[ -f "$in" ] || { echo "Input not found: $in" >&2; exit 1; }

if [ "$audio" = ext ]; then
    [ -n "$aext" ] || { echo "an= needs a file path." >&2; exit 1; }
    case $aext in
        '~/'*) aext=$HOME/${aext#'~/'} ;;
        /*) ;;
        *) aext=$PWD/$aext ;;
    esac
    [ -f "$aext" ] || { echo "Audio not found: $aext" >&2; exit 1; }
    [ -n "$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
            -of default=nw=1:nk=1 "$aext" | head -n1)" ] || {
        echo "No audio stream in: $aext" >&2; exit 1; }
fi


while IFS='=' read -r k v; do
    case $k in
        color_space)     cs=$v ;;
        color_transfer)  ct=$v ;;
        color_primaries) cp_=$v ;;
        color_range)     cr=$v ;;
        bit_rate)        vbr=$v ;;
        avg_frame_rate)  v_avg=$v ;;
        r_frame_rate)    v_r=$v ;;
    esac
done < <(ffprobe -v error -select_streams v:0 \
    -show_entries stream=color_space,color_transfer,color_primaries,color_range,bit_rate,avg_frame_rate,r_frame_rate \
    -of default=nw=1 "$in")

# ---- bitrate ----
bitrate=$vbr
case $bitrate in
    ''|*[!0-9]*)
        # stream bitrate missing (often "N/A"); try container bitrate
        bitrate=$(ffprobe -v error -show_entries format=bit_rate \
                  -of default=nw=1:nk=1 "$in" | head -n1)
        ;;
esac
case $bitrate in
    ''|*[!0-9]*|0) bitrate=10000000 ;;   # last-resort default: 10 Mbps
esac

# ---- fps ----
if [ -z "$fps" ]; then
    fps=$v_avg
    case $fps in ''|0|0/*|*/0) fps=$v_r ;; esac
    case $fps in ''|0|0/*|*/0|*[!0-9/.]*)
        echo "Could not detect frame rate; using 25." >&2; fps=25 ;;
    esac
fi

case $fps in
    */*)
        num=${fps%/*}; den=${fps#*/}
        case $num$den in ''|*[!0-9]*) echo "Invalid fps value." >&2; exit 1 ;; esac
        [ -n "$num" ] && [ -n "$den" ] && [ "$num" -gt 0 ] && [ "$den" -gt 0 ] || {
            echo "Invalid fps value." >&2; exit 1; }
        fpsdec=$(awk -v n="$num" -v d="$den" 'BEGIN{s=sprintf("%.3f",n/d);
                 sub(/0+$/,"",s); sub(/\.$/,"",s); print s}')
        gop=$(awk -v n="$num" -v d="$den" 'BEGIN{g=int(n/d+0.5); if(g<1)g=1; print g}')
        ;;
    *)
        case $fps in ''|.*|*.|*[!0-9.]*|*.*.*) echo "Invalid fps value." >&2; exit 1 ;; esac
        case $fps in *[1-9]*) ;; *) echo "fps must be greater than 0." >&2; exit 1 ;; esac
        fpsdec=$fps; gop=${fps%.*}
        [ -n "$gop" ] && [ "$gop" -ge 1 ] || gop=1
        ;;
esac

# ---- block size / offset ----
case $blk$off in *[!0-9]*) echo "Invalid n/k." >&2; exit 1 ;; esac
[ -n "$blk" ] || { blk=$(( (gop + 2) / 5 )); [ "$blk" -ge 2 ] || blk=5; }
[ -n "$off" ] || { off=$(( blk * 2 / 5 )); [ "$off" -ge 1 ] || off=1; }
[ "$blk" -ge 2 ] && [ "$off" -ge 1 ] && [ "$off" -lt "$blk" ] || {
    echo "Need n>=2 and 1<=k<n." >&2; exit 1; }

# Pick an H.264 encoder: VideoToolbox if usable, otherwise libx264
if ffmpeg -hide_banner -v error -f lavfi -i color=c=black:s=256x256:d=0.1 \
        -c:v h264_videotoolbox -f null - >/dev/null 2>&1; then
    enc=h264_videotoolbox
    encopts=()
elif ffmpeg -hide_banner -v error -encoders 2>/dev/null | grep -q ' libx264 '; then
    enc=libx264
    encopts=(-preset medium)
else
    echo "No usable H.264 encoder (h264_videotoolbox or libx264) found." >&2
    exit 1
fi

pixout=yuv420p
xargs_=(-profile:v high "${encopts[@]}")

known() { [ -n "$1" ] && [ "$1" != unknown ] && [ "$1" != unspecified ]; }
known "$cs"  && xargs_+=(-colorspace "$cs")
known "$ct"  && xargs_+=(-color_trc "$ct")
known "$cp_" && xargs_+=(-color_primaries "$cp_")
known "$cr"  && xargs_+=(-color_range "$cr")

vf=null
[ "$blur" -ge 2 ] && vf="tmix=frames=$blur"
case $cs in
    bt709)            vf="$vf,scale=out_color_matrix=bt709" ;;
    bt470bg|smpte170m) vf="$vf,scale=out_color_matrix=smpte170m" ;;
    bt2020nc)         vf="$vf,scale=out_color_matrix=bt2020" ;;
esac

# ---- names ----
stem=${in%.*}; ext=${in##*.}

if [ "$dev" -eq 1 ]; then
    dname=r3x
    # verbose: reflect the current state, with resolved values
    state=
    [ "$mode" = fs ] && state=${state}_fs
    [ "$blur" -ge 2 ] && state=${state}_mb$blur
    [ "$join" -eq 1 ] && state=${state}_j
    state=${state}_fps$fpsdec
    state=${state}_n${blk}_k${off}

    dname=${dname}${state}
    suffix=_r3x${state}
else
    dname=r3x_"$(date +%s)"
    # plain: name_r3x.ext
    suffix=_r3x
fi

pdir=${in%/*}/$dname
out=${stem}${suffix}.$ext

mkdir "$pdir" || { echo "Cannot create $pdir (remove it first)." >&2; exit 1; }
mkdir "$pdir/seg" "$pdir/enc" "$pdir/pre" || exit 1

trap '[ "$dev" -eq 1 ] || rm -rf "$pdir"' EXIT

# 1. Split at keyframes
ffprobe -v error -select_streams v:0 -skip_frame nokey \
    -show_entries frame=best_effort_timestamp_time -of csv=p=0 "$in" > "$pdir/times_raw"

times=$(ffprobe -v error -select_streams v:0 \
        -show_entries packet=pts_time,flags -of csv=p=0 "$in" \
  | awk -F, '$2 ~ /K/ && $1 ~ /^[0-9.]+$/ {print $1}' \
  | sort -n | sed 1d | paste -sd, -)

if [ -n "$times" ]; then
    ffmpeg -hide_banner -v error -y -i "$in" -map 0:v:0 -an -c copy \
        -f segment -segment_times "$times" -reset_timestamps 1 \
        "$pdir/seg/%05d.mp4" || exit 1
else
    ffmpeg -hide_banner -v error -y -i "$in" -map 0:v:0 -an -c copy \
        "$pdir/seg/00000.mp4" || exit 1
fi

# 2. Process segments
origdir=$PWD

process() {
    local seg=$1 name fr count f i idx limit s1 d1 s2 pre npre files total p start
    name=${seg##*/}; name=${name%.mp4}
    fr=$pdir/fr
    rm -rf "$fr"; mkdir "$fr" || return 1

    ffmpeg -hide_banner -v error -y -i "$seg" -map 0:v:0 -an \
        -fps_mode passthrough "$fr/%05d.png" || return 1

    count=0
    for f in "$fr"/*.png; do [ -f "$f" ] && count=$((count + 1)); done
    [ "$count" -gt 0 ] || return 1

    [ "$mode" = fs ] && { mv -f "$fr/00001.png" "$fr/00000.png" || return 1; }

    limit=$((count + blk - count % blk))
    i=$blk
    while [ "$i" -le "$limit" ]; do
        s1=$fr/$(printf '%05d.png' "$i")
        d1=$fr/$(printf '%05d.png' "$((i - blk + 1))")
        s2=$fr/$(printf '%05d.png' "$((i - off))")
        if [ -f "$s1" ]; then
            if [ "$mode" = fs ]; then
                mv -f "$s1" "$d1" && mv -f "$s2" "$s1" || return 1
            else
                ln -f "$s1" "$d1" || return 1
                [ "$s2" -ef "$s1" ] || ln -f "$s2" "$s1" || return 1
            fi
        fi
        i=$((i + blk))
    done

    if [ "$mode" = fs ]; then
        mkdir "$fr/.redig" || return 1
        idx=1
        for f in "$fr"/*.png; do
            mv -f "$f" "$fr/.redig/$(printf '%05d.png' "$idx")" || return 1
            idx=$((idx + 1))
        done
        mv -f "$fr"/.redig/*.png "$fr"/ || return 1
        rmdir "$fr/.redig"
    fi

    pre=$pdir/pre
    npre=0
    if [ "$join" -eq 1 ] && [ "$blur" -ge 2 ]; then
        for f in "$pre"/*.png; do [ -f "$f" ] && npre=$((npre + 1)); done
    fi

    if [ "$npre" -gt 0 ]; then
        ffmpeg -hide_banner -v error -y \
            -f image2 -framerate "$fps" -start_number 1 -i "$pre/%05d.png" \
            -f image2 -framerate "$fps" -start_number 1 -i "$fr/%05d.png" \
            -filter_complex "[0:v][1:v]concat=n=2:v=1:a=0,$vf,trim=start_frame=$npre,setpts=PTS-STARTPTS[v]" \
            -map "[v]" -c:v "$enc" -b:v "$bitrate" -pix_fmt "$pixout" "${xargs_[@]}" \
            -g "$gop" -r "$fps" -fps_mode cfr -an "$pdir/enc/$name.mp4" || return 1

    else
        ffmpeg -hide_banner -v error -y \
            -f image2 -thread_queue_size 512 -start_number 1 -framerate "$fps" -i "$fr/%05d.png" \
            -vf "$vf" \
            -c:v "$enc" -b:v "$bitrate" -pix_fmt "$pixout" "${xargs_[@]}" \
            -g "$gop" -r "$fps" -fps_mode cfr -an \
            "$pdir/enc/$name.mp4" || return 1
    fi

    # save tail of this segment as pre-roll for the next one
    if [ "$join" -eq 1 ] && [ "$blur" -ge 2 ]; then
        files=("$fr"/*.png); total=${#files[@]}
        p=$((blur - 1)); [ "$p" -le "$total" ] || p=$total
        rm -rf "$pre"; mkdir "$pre" || return 1
        start=$((total - p)); i=1
        while [ "$i" -le "$p" ]; do
            cp -f "${files[$((start + i - 1))]}" "$pre/$(printf '%05d.png' "$i")" || return 1
            i=$((i + 1))
        done
    fi

}

for seg in "$pdir"/seg/*.mp4; do
    [ -f "$seg" ] || { echo "No segments created." >&2; exit 1; }
    process "$seg" || { echo "Failed on $seg" >&2; exit 1; }
done

# 3. Combine video
: > "$pdir/list.txt"
for e in "$pdir"/enc/*.mp4; do printf "file '%s'\n" "$e" >> "$pdir/list.txt"; done

ffmpeg -hide_banner -v error -y -f concat -safe 0 -i "$pdir/list.txt" \
    -c copy "$pdir/video.mp4" || exit 1

# 4. Audio
vdur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 \
       "$pdir/video.mp4" | head -n1)
case $vdur in ''|*[!0-9.]*) vdur= ;; esac
if [ "$audio" = src ] && [ -n "$vdur" ]; then
    sdur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$in" | head -n1)
    case $sdur in ''|*[!0-9.]*) sdur= ;; esac
    if [ -n "$sdur" ] && awk -v a="$sdur" -v b="$vdur" \
         'BEGIN{d=a-b; if(d<0)d=-d; exit !(d>0.1)}'; then
        echo "Warning: video is ${vdur}s but source is ${sdur}s (fs mode or custom fps=)." >&2
        echo "         Source audio will be out of sync. Consider an (no audio) or an=FILE." >&2
    fi
fi

ain=(); amap=(); acodec=(); tlim=()
case $audio in
    src)
        sc=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name \
             -of default=nw=1:nk=1 "$in" | head -n1)
        if [ -n "$sc" ]; then
            ain=(-i "$in"); amap=(-map 1:a:0)
            case $sc in
                aac|mp3|ac3|eac3|alac) acodec=(-c:a copy) ;;
                *) acodec=(-c:a aac -b:a 192k) ;;
            esac
        else
            echo "Source has no audio; output will be silent." >&2
        fi ;;
    ext)
    [ -n "$vdur" ] || { echo "Cannot determine video duration to loop audio." >&2; exit 1; }
    ain=(-stream_loop -1 -i "$aext"); amap=(-map 1:a:0)
    acodec=(-c:a aac -b:a 192k) ;;

esac
[ -n "$vdur" ] && tlim=(-t "$vdur")

ffmpeg -hide_banner -v error -y -i "$pdir/video.mp4" "${ain[@]}" \
    -map 0:v:0 "${amap[@]}" -c:v copy "${acodec[@]}" "${tlim[@]}" \
    -movflags +faststart "$out" || exit 1

cd "$origdir" || exit 1
if [ "$dev" -eq 1 ]; then echo "dev: kept $pdir" >&2; else rm -rf "$pdir"; fi
echo "Created: $out (codec: $enc, pix_fmt: $pixout, bitrate: $bitrate bps, blur: $blur, join: $join, fps: $fpsdec, audio: $audio)"
