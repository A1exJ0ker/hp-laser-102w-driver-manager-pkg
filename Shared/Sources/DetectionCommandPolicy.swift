import Foundation

/// 检测阶段的 lpstat 参数白名单。
///
/// 检测路径只允许只读查询：`-r`、`-e`、`-p <name>`（可带 `-l`）、
/// `-v <name>`、`-a <name>`。任何写操作（lpadmin、`-x`、`-E`）、
/// shell 注入样式参数、额外标志或畸形队列名都必须被拒绝。
/// 该函数是纯函数，不执行任何命令。
enum DetectionCommandPolicy {

    static func isReadOnlyLPStatArguments(_ args: [String]) -> Bool {
        guard !args.isEmpty else { return false }
        guard args.allSatisfy({ isSafeToken($0) }) else { return false }

        switch args[0] {
        case "-r", "-e":
            return args.count == 1

        case "-p":
            return validNameQuery(args, allowsVerbose: true)

        case "-v", "-a":
            return validNameQuery(args, allowsVerbose: false)

        default:
            return false
        }
    }

    private static func validNameQuery(
        _ args: [String],
        allowsVerbose: Bool
    ) -> Bool {
        let remaining = Array(args.dropFirst())

        if allowsVerbose,
           remaining.count == 2,
           remaining[1] == "-l" {
            return isValidQueueName(remaining[0])
        }

        guard remaining.count == 1,
              let name = remaining.first else {
            return false
        }

        return isValidQueueName(name)
    }

    private static func isValidQueueName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-"),
              name.utf8.count <= 255 else { return false }

        return name.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0)
                || CharacterSet.nonBaseCharacters.contains($0)
                || $0 == "_" || $0 == "-"
        }
    }

    private static func isSafeToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }

        let forbidden: Set<Character> = [
            ";", "|", "&", "$", "`", "'", "\"", "\\",
            "<", ">", "*", "?", "(", ")", "{", "}",
            "[", "]", "!", "#", "~", "\n", "\r", "\t", " "
        ]

        return !token.contains { forbidden.contains($0) }
    }
}
