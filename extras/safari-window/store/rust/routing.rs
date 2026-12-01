//! One Safari action per transition. JavaScript awaits each action before resuming.
//! Clicks carry their own state so separate tabs can move concurrently.
#![no_std]

#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    core::arch::wasm32::unreachable()
}

#[repr(i32)]
#[derive(Clone, Copy)]
enum Step {
    Inspect,
    ReadOrigin,
    InspectOrigin,
    CountTabs,
    Restore,
    FocusTab,
    FocusWindow,
    CreateCompact,
    CreateRegular,
    CheckMove,
    MoveTab,
    SaveOrigin,
    Activate,
    Done,
}

#[no_mangle]
pub extern "C" fn next(completed: i32, yes: bool, entering_compact: bool) -> i32 {
    use Step::*;
    let step = match completed {
        -1 => Inspect,
        n if n == Inspect as i32 => {
            if yes {
                ReadOrigin
            } else {
                CreateCompact
            }
        }
        n if n == ReadOrigin as i32 => {
            if yes {
                InspectOrigin
            } else {
                CreateRegular
            }
        }
        n if n == InspectOrigin as i32 => {
            if yes {
                CountTabs
            } else {
                CreateRegular
            }
        }
        n if n == CountTabs as i32 => Restore,
        n if n == Restore as i32 => FocusTab,
        n if n == FocusTab as i32 => FocusWindow,
        n if n == CreateCompact as i32 || n == CreateRegular as i32 => CheckMove,
        n if n == CheckMove as i32 && !yes => MoveTab,
        n if n == CheckMove as i32 || n == MoveTab as i32 => {
            if entering_compact {
                SaveOrigin
            } else {
                Activate
            }
        }
        n if n == SaveOrigin as i32 => Activate,
        _ => Done,
    };
    step as i32
}

#[no_mangle]
pub extern "C" fn restore_index(saved: i32, count: i32) -> i32 {
    saved.clamp(-1, count.max(0))
}
