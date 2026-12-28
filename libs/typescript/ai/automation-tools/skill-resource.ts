import { Server } from '@rasm/mcp/server';
import { Layer } from 'effect';
import { McpServer, Skill } from 'effect/ai';
import { AutomationTools } from '#/tools';

// --- [COMPOSITION] ---------------------------------------------------------------------

const skillResource = Server.useSync(({ uri }) =>
    McpServer.skill(
        Skill.make({
            frontmatter: { name: 'driving-applications', description: 'Use when a step on a Mac application is refused or goes unanswered, or a canvas needs points in an image, covering targets, steps, image points and refusals' },
            instructions: `# [DRIVING_APPLICATIONS]

## [01]-[TARGET]

- \`applications\` with \`action: "open"\` sets the target for the returned \`handle\`. Use a listed instance ID to select one process. Only \`new: true\` permits another launch from that ID
- Steps and views reach an application behind others, so leave \`activate\` out
- \`inspect\` prints a \`ref\` for each control. \`act\` and \`view\` take a \`ref\` or a label path (\`File > Export\`)
- \`inspect\` with \`find\` also lists controls no window shows now. A step on one opens what stands before it first
- An \`early\` reply gives the pending call number. Answer a blocking dialog if needed and check later \`notices\` for \`finished\` with that number. Repeating the original call can perform it twice

## [02]-[STEPS]

- Press a control with \`at\`, set its value with \`to\`, type with \`text\`, and press a shortcut with \`key\` and \`modifiers\`
- Use \`at\` in place of \`pointer\` where a control has an Accessibility action, as the application takes it in the background
- Steps run in order and stop at the first one that fails or goes unanswered
- \`posted\` confirms a send and \`delivered\` confirms receipt. \`inputDelivery.receivedEvent\` is the highest event number seen for this step, starting at 1. Only \`processReceipt\` confirms the final event
- \`observationFailure\` explains missing evidence. A visible change can still confirm the action. Read the control again for \`unanswered\`, \`unansweredMayHaveRun\` or \`posted\` with \`inputDelivery.uncertain\`
- \`unresponsive\` states how long the application has taken no input, and \`circuitOpen\` how long every call to it is refused. Wait that long before the next call
- \`through: "window"\` keeps steps from giving the target focus for a moment. \`from: "focused"\` asks for that focus at once

## [03]-[CANVAS_AND_POINTS]

- Use \`view\` for a canvas, viewport or image, as \`inspect\` lists no control inside it
- Pass the \`image\` of a result as \`space\` with a point \`[x, y]\` in pixels of that image: \`pointer\` of \`act\`, \`at\` of \`inspect\`, or a rectangle in \`of\` of \`view\`
- Points without \`space\` count in the last image of a whole window, so pixels of a rectangle or an element need the \`image\`. \`space: "screen"\` takes points of the screen
- Set \`button: "none"\` to hover, and \`path\` to drag
- Images expire once their window moves, resizes or closes. Call \`view\` again and take the point from its image
- \`observe: ["pixels"]\` reports whether a stroke changed the drawing
- \`recordingGaps\` identifies the step indexes without frames. A gap alone says nothing about whether the step ran

## [04]-[REFUSALS]

| [REASON] | [CAUSE] | [NEXT] |
| :------- | :------ | :----- |
${AutomationTools.recoveries.map(({ reasons, cause, next }) => `| ${reasons.map((reason) => `\`${reason}\``).join(', ')} | ${cause} | ${next} |`).join('\n')}

- \`observe: ["foreground"]\` brings the target forward for that call and puts the earlier application back in front
- \`disturbed\` in an outcome names what a step moved on the screen of the person at the Mac, and \`repaired\` whether it was put back
`,
        }),
        { uri: uri('skills/driving-applications/SKILL.md') },
    ),
).pipe(Layer.unwrap);

// --- [EXPORTS] -------------------------------------------------------------------------

export { skillResource };
