---
name: media-audio
trigger: model_decision
description: "Apply for audio loudness measurement, normalization, speech cleanup, mastering, limiting, transcription, subtitles, or narration (ffmpeg, whisper-cli, yt-dlp, jiwer, voicebox)."
---

# [AUDIO]

- Measure loudness and true peak: `ffmpeg -nostats -hide_banner -i <in> -af ebur128=peak=true:framelog=quiet -f null -`
- Level each stem before mixing in two passes, measure with `ffmpeg -i <stem> -af loudnorm=I=<lufs>:TP=<dbtp>:print_format=json -f null -`, then apply `-af loudnorm=I=<lufs>:TP=<dbtp>:measured_I=<i>:measured_TP=<tp>:measured_LRA=<lra>:measured_thresh=<thresh>:offset=<offset>,aresample=48000 -c:a pcm_s24le`
- Clean speech in order, loudness last: `-af highpass=f=<80>,afftdn=nr=<dB>,acompressor=threshold=<n>dB:ratio=<r>`
- Intermediates stay 48 kHz and lossless: `-af aresample=48000:resampler=soxr -c:a pcm_s24le`
- Master by linear gain with the same two passes at `I=-16:TP=-1:LRA=<measured_LRA>`, a target range under the measured one turns `loudnorm` dynamic
- Reach the target by gain into a limiter at four times the rate
- Limiter chain: `volume=<n>dB,aresample=192000,alimiter=limit=<lin>:level=false,aresample=48000`
- Compress a mono voice before any stereo upmix, upmixed it sits 3 dB lower and compresses less
- Captions a video already carries come before any transcription: `yt-dlp --skip-download --asr <url>`
- Whisper takes 16 kHz mono: `ffmpeg -i <in> -ar 16000 -ac 1 -c:a pcm_s16le <16k.wav>`
- Gate with voice detection, music otherwise turns into invented words: `whisper-cli -f <16k.wav> -l <lang> --vad`
- `whisper-cli` uses `-m ggml-large-v3-turbo-q5_0.bin` and `-vm ggml-silero-v6.2.0.bin` in `~/.local/share/whisper`, usable by ffmpeg `whisper`
- Subtitles and word timing come from one run: `-ojf -osrt -ovtt -of <base>`, per word `-ml 1 -sow`
- Score a transcript against its script: `uvx jiwer -g -r <script.txt> -h <transcript.txt>`
- Score speech as the mean of 16 start offsets, one run varies 0.6 to 3.1%: `-af adelay=<0-37>:all=1`
- Narration is voiced through the `voicebox` MCP server while its app or running server runs
