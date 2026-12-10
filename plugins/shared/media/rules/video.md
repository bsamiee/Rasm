---
trigger: model_decision
description: "Apply for video probing, HDR tone-mapping, frame rate conformance, transcoding, VMAF scoring, stream copying, frame sheets, or YouTube inspection (ffmpeg, ffprobe, ab-av1, yt-dlp, video-sheets, gemini-api, gog)."
---

# [VIDEO]

- Probe before any step: `ffprobe -v error -show_streams -show_format -of json <in>`
- Tone-map HDR to BT.709, a retag alone mislabels pixels
- HDR filter: `zscale=t=linear:npl=<nits>,format=gbrpf32le,zscale=p=bt709,tonemap=<mobius>:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p`
- Hold one timeline rate and place frames by index, 29.97 as 30: `-vf 'setpts=N/(<rate>*TB),fps=<fps>'`
- Repeat frames, never synthesize them: repeats scored VMAF 69 against true frames, `minterpolate` 54
- Conform once to an intra-frame master: `-c:v prores_videotoolbox -profile:v hq -c:a pcm_s24le -ar 48000`
- Encode delivery once from that master: `-c:v libx264 -preset slow -crf <18-22> -g <2*fps> -pix_fmt yuv420p -movflags +faststart`
- Tag delivery color: `setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709:range=tv` as the last filter
- Choose quality by measurement: `ab-av1 crf-search -e libx264 --preset slow --pix-format yuv420p -i <in> --min-vmaf <95>`
- Score delivery against its master, frames paired by index: `[0:v]setpts=N/(<fps>*TB)[d];[1:v]setpts=N/(<fps>*TB)[r];[d][r]libvmaf`
- Finish filtered graphics as 8-bit BT.709 before a 10-bit master: `scale=out_color_matrix=bt709:out_range=tv,format=yuv420p`
- Hardware encoders serve drafts, software encodes the master: `-c:v h264_videotoolbox -q:v <q>`
- Cut and join by stream copy, cuts snap to keyframes: `ffmpeg -ss <t0> -to <t1> -i <in> -c copy <out>`
- Re-wrap a download with its index first, prove streams equal: `-map 0 -c copy -movflags +faststart`, `-map 0 -c copy -f streamhash -`
- Agents read frames and a transcript, never a transcript alone: `video-sheets <video> <dir>` writes labeled 2x2 sheets
- `video-sheets` keeps the last frame before each screen change, `0.01 3 10` after `<dir>` for a room-filmed talk, `0.1 3 30` for a podcast
- Cut detection (`scdet`, `select='gt(scene,0.3)'`) finds hard cuts alone and misses slides and screen recordings
- Public YouTube video with no local frames needed: `gemini-api analyze -i <url> '<question>'` has a Gemini model watch it
- YouTube splits by job: `gog youtube` lists, `gemini-api` watches a public URL, `yt-dlp` downloads for frames, captions, and member videos
- Download the best source with its provenance: `yt-dlp -f 'bv*+ba/b' -S res,fps --write-info-json <url>`
