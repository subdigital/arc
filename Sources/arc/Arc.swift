import ArgumentParser

/// Run by macOS/CLI/ArcTool.swift, the entry point of the `arc` tool.
public struct Arc: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "arc",
        abstract: "Arc issue tracker: projects and tickets with parents and children for you and your coding agents.",
        discussion: """
            Tickets are referred to by case-insensitive identifier (ARC-12, FIC-7, local TEMP-1, or just 12 for ARC-12). A local TEMP alias still works after promotion. If TEMP-1 is ambiguous, use local:TEMP-1 or linear:TEMP-1. Projects are referred to by name.
            Pass --json to any data command for machine-readable output.
            """,
        subcommands: [
            ProjectCommand.self,
            ListCommand.self,
            ShowCommand.self,
            CreateCommand.self,
            UpdateCommand.self,
            CommentCommand.self,
            DeleteCommand.self,
            RelateCommand.self,
            UnrelateCommand.self,
            AttachCommand.self,
            MilestoneCommand.self,
            LabelCommand.self,
            ImportCommand.self,
            SyncCommand.self,
            MCPCommand.self,
            SkillCommand.self,
        ]
    )

    public init() {}
}
