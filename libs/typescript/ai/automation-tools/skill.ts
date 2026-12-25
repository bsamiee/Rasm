import { Server } from '@rasm/mcp/server';
import { Layer } from 'effect';
import { McpServer, Skill } from 'effect/ai';

// --- [VALUES] --------------------------------------------------------------------------

// --- [COMPOSITION] ---------------------------------------------------------------------

const drivingApplications = Server.useSync(({ uri }) =>
    McpServer.skill(
        Skill.make({
            frontmatter: { name: 'driving-applications', description: 'Use when a step on a Mac application is refused or goes unanswered, or a canvas needs points in an image, covering targets, steps, image points and refusals' },
            instructions: `# [DRIVING_APPLICATIONS]

## [01]-[TARGET]

- \`applications\` with \`action: "open"\` sets the target of later calls. Steps and views reach an application behind others, so leave \`activate\` out
- \`inspect\` prints a \`ref\` for each control. \`act\` and \`view\` take a \`ref\` or a label path (\`File > Export\`)
- \`inspect\` with \`find\` also lists controls no window shows now. A step on one opens what stands before it first
- Results open with \`notices\` of dialogs, hangs and exits. A dialog holds the application until a step answers it

## [02]-[STEPS]

- Press a control with \`at\`, set its value with \`to\`, type with \`text\`, and press a shortcut with \`key\` and \`modifiers\`
- Use \`at\` in place of \`pointer\` where a control has an Accessibility action, as the application takes it in the background
- Steps run in order and stop at the first one that fails or goes unanswered
- \`unanswered\` and \`unansweredMayHaveRun\` leave open whether a step ran. Read the control again before the next step
- \`unresponsive\` states how long the application has taken no input, and \`circuitOpen\` how long every call to it is refused. Wait that long before the next call
- \`through: "window"\` keeps steps from giving the target focus for a moment. \`from: "focused"\` asks for that focus at once

## [03]-[CANVAS_AND_POINTS]

- Use \`view\` for a canvas, viewport or image, as \`inspect\` lists no control inside it
- Pass the \`image\` of a result as \`space\` with a point \`[x, y]\` in pixels of that image: \`pointer\` of \`act\`, \`at\` of \`inspect\`, or a rectangle in \`of\` of \`view\`
- Points without \`space\` count in the last image of a whole window, so pixels of a rectangle or an element need the \`image\`. \`space: "screen"\` takes points of the screen
- Set \`button: "none"\` to hover, and \`path\` to drag
- Images expire once their window moves, resizes or closes. Call \`view\` again and take the point from its image
- \`observe: ["pixels"]\` reports whether a stroke changed the drawing

## [04]-[REFUSALS]

| [INDEX] | [REASON]             | [CAUSE]                                             | [NEXT]                                          |
| :-----: | :------------------- | :-------------------------------------------------- | :---------------------------------------------- |
|  [01]   | \`startsWindowDrag\`   | Point lies on a draggable background or window edge | Name a control, or set the window frame with \`to\` |
|  [02]   | \`hardwareButtonHeld\` | Person at the Mac holds a pointer button            | Same step again                                 |
|  [03]   | \`foregroundRequired\` | Menu bar of an application behind another           | \`act\` with \`observe: ["foreground"]\`            |
|  [04]   | \`noBackingStore\`     | Window is on another Space or on no active display  | \`applications\` open with \`activate\`             |
|  [05]   | \`dropRefused\`        | Target does not take what was dragged onto it       | Drop on another control, or copy and paste      |

- \`observe: ["foreground"]\` brings the target forward for that call and puts the earlier application back in front
- \`disturbed\` in an outcome names what a step moved on the screen of the person at the Mac, and \`repaired\` whether it was put back
`,
        }),
        { uri: uri('skills/driving-applications/SKILL.md') },
    ),
).pipe(Layer.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { drivingApplications };
