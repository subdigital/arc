import ArcCore
import ArgumentParser

struct SyncCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync",
        abstract: "Inspect local tracker sync records.",
        subcommands: [Conflicts.self]
    )

    struct Conflicts: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List saved sync conflicts, newest first.",
            subcommands: [Show.self]
        )
        @OptionGroup var global: GlobalOptions

        func run() throws {
            try Self.report(
                global,
                render: { conflicts in
                    guard !conflicts.isEmpty else { return "No sync conflicts." }
                    return conflicts.map(Self.summary).joined(separator: "\n")
                },
                {
                    try TrackerSyncConflict.list()
                }
            )
        }

        struct Show: ParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Show the displaced local fields of a saved sync conflict.")
            @OptionGroup var global: GlobalOptions
            @Argument(help: "The conflict ID from 'arc sync conflicts'.") var id: Int64

            func run() throws {
                try Conflicts.report(
                    global,
                    render: { conflict in
                        """
                        \(Conflicts.summary(conflict))
                        Entity ID: \(conflict.entityId)
                        Remote revision: \(conflict.remoteRevision)

                        Displaced local fields:
                        \(try conflict.localFieldsJSON())
                        """
                    },
                    {
                        try TrackerSyncConflict.detail(id: id)
                    }
                )
            }
        }

        private static func summary(_ conflict: TrackerSyncConflict) -> String {
            let group = conflict.fieldGroup.map { " (\($0))" } ?? ""
            return "\(conflict.id)  \(conflict.entityKind) \(conflict.entityReference)  \(conflict.reason)\(group)"
        }

        private static func report<T: Encodable>(
            _ options: GlobalOptions, render: (T) throws -> String, _ read: () throws -> T
        ) throws {
            do {
                let value = try read()
                print(try options.json ? ArcJSON.string(value) : render(value))
            } catch {
                try CLI.fail(error, json: options.json)
            }
        }
    }
}
