---
trigger: model_decision
description: "Apply for AI image, video, music, voice, or SVG generation, edits, upscales, or 3D-to-video pipelines (gemini-api, higgsfield, hyperframes, ffmpeg)."
---

# [GENERATIVE_MEDIA]

- Gemini API jobs run as `gslot exec <slot> -- gemini-api`, one slot's key project holding uploads, generations, and downloads of a job
- Scripted images, cutouts, masks, upscales, and SVG layers use `gemini-api image` (`gemini-nano-banana-3`; `--background`, `--mask`, `--task`)
- Technical CAD and architectural stills require geometric diffing (`magick compare`) before accepting any generative upscale
- Trained character identity stills alone route to `higgsfield` (`text2image_soul_v2` or `soul_cinematic`)
- Scripted video generation, edits, and extensions use `gemini-api video` (`gemini-omni-1.2-flash`; `--resolution`, `--aspect-ratio`)
- Chain video turns with `--previous-interaction-id` and set length with `--body '{"response_format":{"duration":"10s"}}'`
- Audio regeneration on video edits strips source audio locally (`ffmpeg -i <in> -c:v copy -an <muted>`) before passing `-i <muted>`
- Interactive video and zero-credit stills run in Google Flow web UI; interactive multi-stem scoring runs in Google Flow Music web UI
- Third-party video tiers via `higgsfield` CLI: `happy_wan` 480p drafts, `magi_2` 1080p 3D V2V/VFX, `seedance_2_5 --draft true` then `--draft_job_id`
- Google models (`veo*`, `gemini_omni*`, `nano_banana*`) and music (`elevenlabs_music*`, `sonilo_music`) stay on `gemini-api` or Google web apps
- Promptless `higgsfield` calls close stdin (`< /dev/null`), pre-check `generate cost`, reconcile `5xx` via `generate list`, and stay signed in
- Scripted music uses `gemini-api music -m lyria-3.5 --body '{"response_format":{"mime_type":"audio/wav"}}'`; SFX uses `higgsfield` `seed_audio_1_5`
- Bulk image, texture, and video sweeps use Gemini Batch API or `service_tier="flex"` (half price), with `cache_control: {"mode": "off"}` on one-shots
- Heavy Cycles OptiX, 3DGS, and commercial-safe ComfyUI (`Wan 2.2`, `LTX-2.5`, `Qwen Image Edit`) offload to Colab G4 before `hyperframes` compositing
- Automated visual QA of rendered frames runs through `gemini-api decide` (`gemini-decision-1`)
