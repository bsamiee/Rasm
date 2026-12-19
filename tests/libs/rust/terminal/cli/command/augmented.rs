use clap::builder::StyledStr;
use clap::{Args, CommandFactory as _, Parser};
use rasm_cli::command::Augmented;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Args)]
#[command(about = "Incorrect options description", long_about = "Incorrect options long description")]
struct Options {
    #[arg(long)]
    verbose: bool,
}

#[derive(Debug, Parser)]
#[command(name = "example", about = "Short program description", long_about = "Long program description")]
struct Arguments {
    #[arg(long)]
    count: u32,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn augmentation_keeps_program_descriptions_and_parses_both_arg_sets() -> Result<(), clap::Error> {
    let commands = [Augmented::<Options, Arguments>::command(), Augmented::<Options, Arguments>::command_for_update()];
    let about = StyledStr::from("Short program description");
    let long_about = StyledStr::from("Long program description");
    assert_eq!(commands.each_ref().map(|command| (command.get_about(), command.get_long_about())), [(Some(&about), Some(&long_about)); 2]);
    let mut parsed = Augmented::<Options, Arguments>::try_parse_from(["example", "--count", "3", "--verbose"])?;
    assert_eq!((parsed.args.count, parsed.options.verbose), (3, true));
    parsed.try_update_from(["example", "--count", "8"])?;
    assert_eq!((parsed.args.count, parsed.options.verbose), (8, false));
    Ok(())
}
