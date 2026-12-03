//! Per-turn authorization inherited by delegated agent threads.
use std::cell::RefCell;
use std::sync::Arc;

type Authorize = dyn Fn(&str, &str) -> Result<(), String> + Send + Sync;

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Deserialize, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum ToolAccess {
    Off,
    Ask,
    Full,
}

impl ToolAccess {
    pub(crate) fn instruction(self) -> &'static str {
        match self {
            Self::Off => "Tools are disabled for this request. When asked about capabilities, explain both facts: \
                you can use tools when enabled, and you cannot currently call them or see which are connected.",
            Self::Ask => "Each tool call requires the user's approval in Cloudling's interactive UI.",
            Self::Full => "You can call the available tools without a separate approval prompt.",
        }
    }
}

#[derive(Clone)]
pub struct ToolGate {
    access: Arc<dyn Fn() -> ToolAccess + Send + Sync>,
    authorize: Arc<Authorize>,
}

impl ToolGate {
    pub fn new(
        access: impl Fn() -> ToolAccess + Send + Sync + 'static,
        authorize: impl Fn(&str, &str) -> Result<(), String> + Send + Sync + 'static,
    ) -> Self {
        Self { access: Arc::new(access), authorize: Arc::new(authorize) }
    }
}

/// For a tool-capable session, use the same access snapshot for the prompt and the schemas.
/// A pending call can be revoked between two requests in the same agent turn.
pub fn prepare_request(system_prompt: &mut Vec<String>) -> bool {
    let Some(gate) = current() else {
        return true;
    };
    let access = (gate.access)();
    crate::prompt::insert_server_tool_sections(system_prompt, access);
    access != ToolAccess::Off
}

thread_local! {
    static GATE: RefCell<Option<ToolGate>> = const { RefCell::new(None) };
}

pub struct GateScope(Option<ToolGate>, std::marker::PhantomData<std::rc::Rc<()>>);

pub fn install(gate: Option<ToolGate>) -> GateScope {
    GateScope(GATE.replace(gate), std::marker::PhantomData)
}

impl Drop for GateScope {
    fn drop(&mut self) {
        GATE.replace(self.0.take());
    }
}

pub fn current() -> Option<ToolGate> {
    GATE.with_borrow(Clone::clone)
}

pub fn authorize(name: &str, input: &str) -> Result<(), String> {
    current().map_or(Ok(()), |gate| (gate.authorize)(name, input))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    #[test]
    fn provider_requests_follow_revocation_and_preserve_the_preset() {
        let mode = Arc::new(Mutex::new(ToolAccess::Ask));
        let policy = Arc::clone(&mode);
        let _scope = install(Some(ToolGate::new(move || *policy.lock().unwrap(), |_, _| Ok(()))));
        let mut base = crate::server_prompt("2026-01-01", true).unwrap();
        base.push("Your name is Kora.".into());
        for access in [ToolAccess::Ask, ToolAccess::Full, ToolAccess::Off] {
            *mode.lock().unwrap() = access;
            let mut request = base.clone();
            assert_eq!(prepare_request(&mut request), access != ToolAccess::Off);
            assert!(request[0].contains("AI agent in Cloudling"));
            assert!(request[1].contains(access.instruction()));
            assert_eq!(request.last().unwrap(), "Your name is Kora.");
            if access == ToolAccess::Off {
                assert_eq!(request.len(), base.len() + 1);
            }
        }
    }
}
