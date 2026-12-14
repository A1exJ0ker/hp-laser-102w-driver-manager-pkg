import Foundation

/// Central execution policy for the fixed CLI transport.
///
/// Read-only commands may execute without administrator authorization.
/// Privileged write commands are limited to the implemented fixed-command set
/// and may only pass through the explicit privileged write path after
/// per-operation user confirmation. The macOS administrator authorization
/// dialog and the root CLI's own validation remain mandatory.
struct HP102WCTLExecutionPolicy: Sendable, Equatable {
    let allowedReadOnlyCommands: Set<HP102WCTLCommand>
    let allowedPrivilegedCommands: Set<HP102WCTLCommand>

    init(
        allowedReadOnlyCommands: Set<HP102WCTLCommand> = HP102WCTLCommand.implementedReadOnlyCommands,
        allowedPrivilegedCommands: Set<HP102WCTLCommand> = HP102WCTLCommand.implementedWriteCommands
    ) {
        self.allowedReadOnlyCommands = allowedReadOnlyCommands
        self.allowedPrivilegedCommands = allowedPrivilegedCommands
    }

    func validate(_ invocation: HP102WCTLInvocation) throws {
        if invocation.requiresAuthorization {
            guard allowedPrivilegedCommands.contains(invocation.command),
                  HP102WCTLCommand.implementedWriteCommands.contains(invocation.command) else {
                throw HP102WCTLExecutionError.commandRejectedByPolicy(invocation.command)
            }
            return
        }
        guard allowedReadOnlyCommands.contains(invocation.command), invocation.command.isReadOnly else {
            throw HP102WCTLExecutionError.commandRejectedByPolicy(invocation.command)
        }
    }
}
