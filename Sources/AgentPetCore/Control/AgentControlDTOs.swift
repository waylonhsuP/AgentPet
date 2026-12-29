import Foundation

// MARK: - Control Plane Wire DTOs

internal extension AgentControlService {
    struct SpawnRequest: Decodable {
        let providerId: String
        let directoryPath: String
        let model: String?
        let initialPrompt: String?
        let callerPid: Int32?
        let resumeSessionId: String?
    }

    struct SendRequest: Decodable {
        let text: String
        let callerPid: Int32?
    }

    struct WaitRequest: Decodable {
        let pids: [Int32]?
        let timeoutSeconds: Double?
        let mode: String?
    }

    struct ListAgentsResponse: Encodable {
        let ok: Bool
        let count: Int
        let agents: [AgentDTO]
    }

    struct AgentDTO: Encodable {
        let pid: Int32
        let providerId: String
        let cwd: String?
        let projectLabel: String
        let state: String
        let statusDetail: String
        let isManagedPTY: Bool
        let isWaitingApproval: Bool
        let ownerPid: Int32?
        let lastActivity: String?
        let transportMode: String?
        let pendingApproval: ApprovalRequest?
    }

    struct SpawnResponse: Encodable {
        let ok: Bool
        let pid: Int32
        let sessionId: String
        let cliSessionId: String?
        let ownerPid: Int32?
        let state: String
        let promptSent: Bool
        let needsHumanApproval: Bool?
        let transportMode: String
        let pendingApproval: ApprovalRequest?
    }

    struct SendResponse: Encodable {
        let ok: Bool
        let pid: Int32
        let channel: String
    }

    struct TranscriptMessageDTO: Encodable {
        let role: String
        let text: String
        let toolName: String?
        let timestamp: String?
    }

    struct AgentOutputResponse: Encodable {
        let ok: Bool
        let pid: Int32
        let providerId: String
        let state: String
        let sessionId: String?
        let currentModel: String?
        let messages: [TranscriptMessageDTO]
        let transportMode: String
        let pendingApproval: ApprovalRequest?
    }

    struct WaitTargetResultDTO: Encodable {
        let pid: Int32
        let providerId: String?
        let state: String
        let reason: String
        let statusDetail: String?
        let isWaitingApproval: Bool
        let lastAssistantMessage: String?
        let pendingApproval: ApprovalRequest?
    }

    struct WaitResponse: Encodable {
        let ok: Bool
        let mode: String
        let timedOut: Bool
        let elapsedSeconds: Double
        let results: [WaitTargetResultDTO]
    }

    struct DeleteAgentResponse: Encodable {
        let ok: Bool
        let pid: Int32
        let terminated: Bool
    }
}
