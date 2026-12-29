use crate::models::{AgentInstance, AgentState};
use chrono::{DateTime, Duration, Utc};
use std::collections::{HashMap, HashSet};

/// Tracks per-agent unread state so idle agents with unseen new replies stand out
/// without falsely flagging pre-existing idle sessions on app startup.
#[derive(Debug, Default, Clone)]
pub struct UnreadStateTracker {
    seen_ids: HashSet<String>,
    previous_state_by_id: HashMap<String, AgentState>,
    last_read_activity_by_id: HashMap<String, DateTime<Utc>>,
    unread_ids: HashSet<String>,
}

impl UnreadStateTracker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn evaluate(
        &mut self,
        agent_id: &str,
        state: AgentState,
        last_activity: Option<DateTime<Utc>>,
        is_currently_viewing: bool,
        now: DateTime<Utc>,
    ) -> bool {
        if !self.seen_ids.contains(agent_id) {
            self.seen_ids.insert(agent_id.to_string());
            self.previous_state_by_id.insert(agent_id.to_string(), state);
            self.last_read_activity_by_id
                .insert(agent_id.to_string(), last_activity.unwrap_or(now));
            return false;
        }

        let previous_state = self
            .previous_state_by_id
            .insert(agent_id.to_string(), state);

        if is_currently_viewing {
            self.unread_ids.remove(agent_id);
            let candidate = last_activity.unwrap_or(now);
            let entry = self
                .last_read_activity_by_id
                .entry(agent_id.to_string())
                .or_insert(candidate);
            if candidate > *entry {
                *entry = candidate;
            }
            return false;
        }

        if state == AgentState::Working {
            self.unread_ids.remove(agent_id);
            return false;
        }

        let transitioned_from_working = previous_state == Some(AgentState::Working);
        let has_newer_activity = match (last_activity, self.last_read_activity_by_id.get(agent_id)) {
            (Some(act), Some(last_read)) => (act - *last_read) > Duration::seconds(1),
            _ => false,
        };

        if transitioned_from_working || has_newer_activity {
            self.unread_ids.insert(agent_id.to_string());
        }

        self.unread_ids.contains(agent_id)
    }

    pub fn mark_as_read(
        &mut self,
        agent_id: &str,
        last_activity: Option<DateTime<Utc>>,
        now: DateTime<Utc>,
    ) {
        self.unread_ids.remove(agent_id);
        let baseline = last_activity.map(|a| a.max(now)).unwrap_or(now);
        let entry = self
            .last_read_activity_by_id
            .entry(agent_id.to_string())
            .or_insert(baseline);
        if baseline > *entry {
            *entry = baseline;
        }
    }

    pub fn mark_all_as_read(&mut self, agents: &[AgentInstance], now: DateTime<Utc>) {
        self.unread_ids.clear();
        for agent in agents {
            let id = agent.id();
            let baseline = agent.last_activity.map(|a| a.max(now)).unwrap_or(now);
            let entry = self
                .last_read_activity_by_id
                .entry(id)
                .or_insert(baseline);
            if baseline > *entry {
                *entry = baseline;
            }
        }
    }

    pub fn prune(&mut self, active_ids: &HashSet<String>) {
        self.seen_ids.retain(|id| active_ids.contains(id));
        self.previous_state_by_id
            .retain(|id, _| active_ids.contains(id));
        self.last_read_activity_by_id
            .retain(|id, _| active_ids.contains(id));
        self.unread_ids.retain(|id| active_ids.contains(id));
    }
}
