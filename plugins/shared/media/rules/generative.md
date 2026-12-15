---
trigger: model_decision
description: "Apply for AI image, video, music, voice, or SVG generation, edits, upscales, or 3D-to-video pipelines (gemini-api, higgsfield, hyperframes, ffmpeg)."
---

# [GENERATIVE_MEDIA]

- Compare accepted references, duration, resolution and editing controls. Use the quote from the service running the operation
- Use Flow for interactive visual studies and Flow Music for arranging a cue. Read the signed-in account and the quote shown for the operation
- Read `gemini-api models` for the CLI catalog or `gemini-api models list` for live availability
- Read the operation's `--help` for inputs and its `--schema` when supplying a JSON `--body`
- Use `tool:google` for Gemini funding and project selection
- Save the interaction ID from `video --async`. Resume a reserved video with `gslot api --job <job> video --resume <id>`
- Resume an unreserved video under its originating project with `gemini-api video --resume <id>`
- Read the exact model and operation in the Gemini price list before choosing Batch or Flex
- Use `higgsfield workspace status` and `model get`. Quote with `generate cost` and keep the generation ID. A quote can upload local files
- Close stdin for promptless Higgsfield calls. Read `generate get` or job history before repeating a submission with an unknown result
- Match the camera and compare openings and silhouettes across frames
- Keep measured geometry in the render and generated work on separate layers
- Keep the source clip and sound separate. Remove the audio from an edit input with `ffmpeg -i <in> -c:v copy -an <out>`
- Use Colab for attended, exportable experiments and an explicit worker for delivery renders
- Hand off files with their revision, settings, and usage terms
- Finish titles and motion graphics over the accepted master in HyperFrames
