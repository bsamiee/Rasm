---
name: media-generative
trigger: model_decision
description: "Apply for AI image, video, music, voice, or SVG generation, edits, upscales, or 3D-to-video pipelines (gemini-api, higgsfield, hyperframes, ffmpeg)."
---

# [GENERATIVE_MEDIA]

- Compare accepted references, duration, resolution and editing controls. Use the quote from the service running the operation
- Use Flow for interactive visual studies and Flow Music for arranging a cue. Read the signed-in account and the quote shown for the operation
- Run `gemini-api models list` to see the paying project's live catalog
- Read the operation's `--help` for inputs and its `--schema` when supplying a JSON `--body`
- Use `tool:google` for Gemini funding and project selection
- Submit with `gemini-api video --async`. Save the payer and interaction ID together
- Resume with `gemini-api video --resume <id>` under the same payer. Keep uploads and downloads there too
- Read the exact model and operation in the Gemini price list before choosing Batch or Flex
- Higgsfield MCP reads the active `higgsfield` login. Select the workspace with `list_workspaces` and `select_workspace`, then read `balance` and `models_explore`. Use the offer and estimate returned for that client and keep the generation ID
- For CLI work use `higgsfield workspace status` and `model get`. Quote with `generate cost`. A quote can upload local files
- Close stdin for promptless Higgsfield calls. Read `generate get` or job history before repeating a submission with an unknown result
- Match the camera and compare openings and silhouettes across frames
- Keep measured geometry in the render and generated work on separate layers
- Keep the source clip and sound separate. Remove the audio from an edit input with `ffmpeg -i <in> -c:v copy -an <out>`
- Use Colab for attended, exportable experiments and an explicit worker for delivery renders
- Hand off files with their revision, settings, and usage terms
- Finish titles and motion graphics over the accepted master in HyperFrames
