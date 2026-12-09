import Foundation

/// The parts of llbuild's `manifest.json` that feed rule signatures.
struct BuildManifest {
    struct Command {
        var name: String
        let tool: String
        var description: String
        var inputs: [String]
        var outputs: [String]
        let allowMissingInputs: Bool
        let allowModifiedOutputs: Bool
        let alwaysOutOfDate: Bool
        // `shell` commands only:
        var arguments: [String]
        var environment: [(String, String)]
        var workingDirectory: String
        var dependencyPaths: [String]
        let dependencyStyle: String?
        let canSafelyInterrupt: Bool
        /// The signature Swift Build wrote for a `shell` command.
        let signature: String?

        /// `ExternalCommand::getSignature()`: name, input names, output names and three flags.
        func externalSignature() -> UInt64 {
            var value = LLVMHash.hash(name)
            for input in inputs { value = LLVMHash.combine(value, Array(input.utf8)) }
            for output in outputs { value = LLVMHash.combine(value, Array(output.utf8)) }
            value = LLVMHash.combine(value, allowMissingInputs)
            value = LLVMHash.combine(value, allowModifiedOutputs)
            return LLVMHash.combine(value, alwaysOutOfDate)
        }

        func mapped(_ transform: (String) -> String) -> Command {
            var copy = self
            copy.name = transform(name)
            copy.description = transform(description)
            copy.inputs = inputs.map(transform)
            copy.outputs = outputs.map(transform)
            copy.arguments = arguments.map(transform)
            copy.environment = environment.map { (transform($0.0), transform($0.1)) }
            copy.workingDirectory = transform(workingDirectory)
            copy.dependencyPaths = dependencyPaths.map(transform)
            return copy
        }
    }

    let commands: [Command]
    /// For every node, the names of the commands producing it, in manifest order.
    let producers: [String: [String]]

    init(contentsOf path: String) throws {
        let json = try OrderedJSON(data: Data(contentsOf: URL(fileURLWithPath: path)))
        var commands: [Command] = []
        var producers: [String: [String]] = [:]
        for (name, body) in json["commands"]?.members ?? [] {
            let dependencies = body["deps"]
            let command = Command(
                name: name,
                tool: body["tool"]?.string ?? "",
                description: body["description"]?.string ?? "",
                inputs: body["inputs"]?.strings ?? [],
                outputs: body["outputs"]?.strings ?? [],
                allowMissingInputs: body["allow-missing-inputs"]?.isTrue ?? false,
                allowModifiedOutputs: body["allow-modified-outputs"]?.isTrue ?? false,
                alwaysOutOfDate: body["always-out-of-date"]?.isTrue ?? false,
                arguments: body["args"]?.strings ?? [],
                environment: (body["env"]?.members ?? []).map { ($0.key, $0.value.string ?? "") },
                workingDirectory: body["working-directory"]?.string ?? "",
                dependencyPaths: dependencies?.string.map { [$0] } ?? dependencies?.strings ?? [],
                dependencyStyle: body["deps-style"]?.string,
                canSafelyInterrupt: body["can-safely-interrupt"].map(\.isTrue) ?? true,
                signature: body["signature"]?.string)
            commands.append(command)
            for output in command.outputs { producers[output, default: []].append(name) }
        }
        self.commands = commands
        self.producers = producers
    }

    private init(commands: [Command], producers: [String: [String]]) {
        self.commands = commands
        self.producers = producers
    }

    /// The same manifest with every name passed through `transform`.
    func mapped(_ transform: (String) -> String) -> BuildManifest {
        var producers: [String: [String]] = [:]
        for (node, names) in self.producers { producers[transform(node)] = names.map(transform) }
        return BuildManifest(commands: commands.map { $0.mapped(transform) }, producers: producers)
    }

    /// `BuildNode::getSignature()`: whether the node is not a plain file, then its producers.
    func nodeSignature(_ name: String) -> UInt64 {
        let isVirtual = name.hasPrefix("<") && name.hasSuffix(">")
        var value = LLVMHash.combine(0, isVirtual || name.hasSuffix("/"))
        for producer in producers[name] ?? [] { value = LLVMHash.combine(value, Array(producer.utf8)) }
        return value
    }
}
