use agentpet_mcp::{ControlClientConfig, McpServer};
use tokio::io::{self, AsyncBufReadExt, AsyncWriteExt, BufReader};

#[tokio::main]
async fn main() {
    let server = McpServer::new(ControlClientConfig::from_env());
    let stdin = io::stdin();
    let mut stdout = io::stdout();
    let mut lines = BufReader::new(stdin).lines();

    while let Ok(Some(line)) = lines.next_line().await {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(response) = server.handle_line(trimmed).await {
            match serde_json::to_string(&response) {
                Ok(mut json_line) => {
                    json_line.push('\n');
                    if let Err(err) = stdout.write_all(json_line.as_bytes()).await {
                        eprintln!("[AgentPetMCP] Failed to write stdout: {err}");
                        break;
                    }
                    let _ = stdout.flush().await;
                }
                Err(err) => {
                    eprintln!("[AgentPetMCP] Failed to serialize JSON-RPC response: {err}");
                }
            }
        }
    }
}
