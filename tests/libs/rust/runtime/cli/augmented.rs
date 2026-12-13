use clap::{Args, CommandFactory as _, Parser};
use rasm_cli::Augmented;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Args)]
#[command(
    about = "Incorrect options description",
    long_about = "Incorrect options long description"
)]
struct Options {
    #[arg(long)]
    verbose: bool,
}

#[derive(Debug, Parser)]
#[command(
    name = "example",
    about = "Short program description",
    long_about = "Long program description"
)]
struct Arguments {
    #[arg(long)]
    count: u32,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn augmentation_keeps_program_descriptions_and_parses_both_arg_sets() -> Result<(), clap::Error> {
    let command = Augmented::<Options, Arguments>::command();
    let updated = Augmented::<Options, Arguments>::command_for_update();
    assert_eq!(
        (
            command.get_about().map(ToString::to_string),
            command.get_long_about().map(ToString::to_string),
            updated.get_about().map(ToString::to_string),
            updated.get_long_about().map(ToString::to_string)
        ),
        (
            Some("Short program description".into()),
            Some("Long program description".into()),
            Some("Short program description".into()),
            Some("Long program description".into())
        )
    );
    let mut parsed =
        Augmented::<Options, Arguments>::try_parse_from(["example", "--count", "3", "--verbose"])?;
    assert_eq!((parsed.args.count, parsed.options.verbose), (3, true));
    parsed.try_update_from(["example", "--count", "8"])?;
    assert_eq!((parsed.args.count, parsed.options.verbose), (8, false));
    Ok(())
}
