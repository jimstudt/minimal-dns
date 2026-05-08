import PackagePlugin

@main
struct IngestTable46: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        guard let sourceTarget = target as? SourceModuleTarget else {
            return []
        }

        let inputFile = sourceTarget.directoryURL.appending(path: "IdnaMappingTable.txt")
        let outputFile = context.pluginWorkDirectoryURL.appending(path: "IdnaMappingTable+Data.swift")
        let tool = try context.tool(named: "IngestTable46Tool")

        return [
            .buildCommand(
                displayName: "Generating IDNA table data for \(target.name)",
                executable: tool.url,
                arguments: [
                    inputFile.path(),
                    outputFile.path()
                ],
                inputFiles: [
                    inputFile
                ],
                outputFiles: [
                    outputFile
                ]
            )
        ]
    }
}
