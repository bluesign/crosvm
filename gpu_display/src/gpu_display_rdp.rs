// Copyright 2024 The ChromiumOS Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

//! RDP server display backend for crosvm.
//!
//! Starts an embedded RDP server using `ironrdp-server`. The VM's framebuffer is streamed to any
//! connected RDP client, and the RDP client's keyboard/mouse input is forwarded to the guest.

use std::net::SocketAddr;
use std::num::NonZeroU16;
use std::num::NonZeroUsize;
use std::sync::atomic::AtomicBool;
use std::sync::atomic::Ordering;
use std::sync::mpsc;
use std::sync::Arc;
use std::sync::Mutex;

use base::error;
use base::info;
use base::AsRawDescriptor;
use base::Event;
use base::RawDescriptor;
use base::VolatileSlice;
use bytes::Bytes;
use ironrdp_server::BitmapUpdate;
use ironrdp_server::DesktopSize;
use ironrdp_server::DisplayUpdate;
use ironrdp_server::KeyboardEvent;
use ironrdp_server::MouseEvent;
use ironrdp_server::PixelFormat;
use ironrdp_server::RdpServer;
use ironrdp_server::RdpServerDisplay;
use ironrdp_server::RdpServerDisplayUpdates;
use ironrdp_server::RdpServerInputHandler;
use ironrdp_displaycontrol::pdu::DisplayControlMonitorLayout;
use linux_input_sys::virtio_input_event;
use tokio::sync::Notify;
use vm_control::gpu::DisplayParameters;

use crate::DisplayT;
use crate::EventDeviceKind;
use crate::GpuDisplayError;
use crate::GpuDisplayEvents;
use crate::GpuDisplayFramebuffer;
use crate::GpuDisplayResult;
use crate::GpuDisplaySurface;
use crate::SurfaceType;
use crate::SysDisplayT;

// Linux input event codes
const EV_SYN: u16 = 0x00;
const EV_KEY: u16 = 0x01;
const EV_REL: u16 = 0x02;
const EV_ABS: u16 = 0x03;
const SYN_REPORT: u16 = 0x00;
const BTN_LEFT: u16 = 0x110;
const BTN_RIGHT: u16 = 0x111;
const BTN_MIDDLE: u16 = 0x112;
const BTN_SIDE: u16 = 0x113;
const BTN_EXTRA: u16 = 0x114;
const REL_WHEEL: u16 = 0x08;
const REL_HWHEEL: u16 = 0x06;
const ABS_X: u16 = 0x00;
const ABS_Y: u16 = 0x01;

/// RDP scancode set 1 to Linux keycode mapping.
/// Index = RDP scancode (code field), value = Linux keycode.
/// Extended scancodes (extended=true) are handled separately.
fn rdp_scancode_to_linux(code: u8, extended: bool) -> Option<u16> {
    // Standard (non-extended) scancodes - scancode set 1 to Linux keycode mapping.
    // This covers the most common keys. The mapping is 1:1 for most keys since Linux
    // keycodes are based on scancode set 1.
    if !extended {
        // Scancodes 1-88 map directly to Linux keycodes 1-88 for the main keyboard
        if code >= 1 && code <= 88 {
            return Some(code as u16);
        }
        return None;
    }

    // Extended scancodes (E0 prefix in scancode set 1)
    match code {
        0x1C => Some(96),  // KEY_KPENTER
        0x1D => Some(97),  // KEY_RIGHTCTRL
        0x35 => Some(98),  // KEY_KPSLASH
        0x38 => Some(100), // KEY_RIGHTALT
        0x47 => Some(102), // KEY_HOME
        0x48 => Some(103), // KEY_UP
        0x49 => Some(104), // KEY_PAGEUP
        0x4B => Some(105), // KEY_LEFT
        0x4D => Some(106), // KEY_RIGHT
        0x4F => Some(107), // KEY_END
        0x50 => Some(108), // KEY_DOWN
        0x51 => Some(109), // KEY_PAGEDOWN
        0x52 => Some(110), // KEY_INSERT
        0x53 => Some(111), // KEY_DELETE
        0x5B => Some(125), // KEY_LEFTMETA
        0x5C => Some(126), // KEY_RIGHTMETA
        0x5D => Some(127), // KEY_COMPOSE
        _ => None,
    }
}

/// Shared state between sync display side and async RDP server side.
struct RdpSharedState {
    /// Framebuffer pixel data (XRGB8888).
    framebuffer: Vec<u8>,
    width: u32,
    height: u32,
    stride: u32,
    /// Set to true when flip() copies new data; cleared after RDP reads it.
    dirty: bool,
    /// Resolution requested by the RDP client via display control.
    requested_resolution: Option<(u32, u32)>,
    /// When set, signals the virtio-gpu device that display config changed,
    /// causing it to notify the guest via config interrupt.
    scanout_updated: Option<Arc<AtomicBool>>,
}

// -- Local framebuffer for the surface (sync side) --

struct Buffer {
    width: u32,
    _height: u32,
    bytes_per_pixel: u32,
    bytes: Vec<u8>,
}

impl Buffer {
    fn as_volatile_slice(&mut self) -> VolatileSlice {
        VolatileSlice::new(self.bytes.as_mut_slice())
    }

    fn stride(&self) -> usize {
        (self.bytes_per_pixel as usize) * (self.width as usize)
    }

    fn bytes_per_pixel(&self) -> usize {
        self.bytes_per_pixel as usize
    }
}

/// Surface exposed to the virtio-gpu device. Holds a local framebuffer that the guest renders into.
struct RdpSurface {
    width: u32,
    height: u32,
    buffer: Option<Buffer>,
    shared_state: Arc<Mutex<RdpSharedState>>,
    notify: Arc<Notify>,
}

impl RdpSurface {
    fn lazily_allocate_buffer(&mut self) -> Option<&mut Buffer> {
        if self.buffer.is_none() {
            let bytes_per_pixel: u32 = 4; // XRGB8888
            let bytes_total = (self.width as u64) * (self.height as u64) * (bytes_per_pixel as u64);
            self.buffer = Some(Buffer {
                width: self.width,
                _height: self.height,
                bytes_per_pixel,
                bytes: vec![0; bytes_total as usize],
            });
        }
        self.buffer.as_mut()
    }
}

impl GpuDisplaySurface for RdpSurface {
    fn framebuffer(&mut self) -> Option<GpuDisplayFramebuffer> {
        let framebuffer = self.lazily_allocate_buffer()?;
        let framebuffer_stride = framebuffer.stride() as u32;
        let framebuffer_bytes_per_pixel = framebuffer.bytes_per_pixel() as u32;
        Some(GpuDisplayFramebuffer::new(
            framebuffer.as_volatile_slice(),
            framebuffer_stride,
            framebuffer_bytes_per_pixel,
        ))
    }

    fn flip(&mut self) {
        if let Some(buf) = &self.buffer {
            let mut state = self.shared_state.lock().unwrap();
            // If the surface dimensions changed, resize the shared framebuffer.
            if state.width != self.width || state.height != self.height {
                state.width = self.width;
                state.height = self.height;
                state.stride = self.width * 4;
                state.framebuffer.resize((self.width * self.height * 4) as usize, 0);
            }
            state.framebuffer.copy_from_slice(&buf.bytes);
            state.dirty = true;
            self.notify.notify_one();
        }
    }
}

/// Input event sent from the async RDP input handler to the sync display backend.
enum RdpInputEvent {
    Keyboard(Vec<virtio_input_event>),
    Mouse(Vec<virtio_input_event>),
}

/// The sync display backend. Owns shared state, receives input events from the async RDP server.
pub struct DisplayRdp {
    /// eventfd used for poll wakeup when input events arrive.
    event: Event,
    /// Receives input events from the async RDP input handler.
    input_rx: mpsc::Receiver<RdpInputEvent>,
    /// Shared state with the async RDP server.
    shared_state: Arc<Mutex<RdpSharedState>>,
    /// Notify handle to wake the async display update stream.
    notify: Arc<Notify>,
}

impl DisplayRdp {
    pub fn new(listen_addr: SocketAddr) -> GpuDisplayResult<DisplayRdp> {
        let event = Event::new().map_err(|_| GpuDisplayError::CreateEvent)?;
        let (input_tx, input_rx) = mpsc::channel();

        let shared_state = Arc::new(Mutex::new(RdpSharedState {
            framebuffer: vec![0; 1024 * 768 * 4],
            width: 1024,
            height: 768,
            stride: 1024 * 4,
            dirty: false,
            requested_resolution: None,
            scanout_updated: None,
        }));

        let notify = Arc::new(Notify::new());

        let event_clone = event.try_clone().map_err(|_| GpuDisplayError::CreateEvent)?;
        let shared_state_clone = shared_state.clone();
        let notify_clone = notify.clone();

        // Spawn the async RDP server on a dedicated tokio runtime thread.
        std::thread::Builder::new()
            .name("rdp-server".to_string())
            .spawn(move || {
                let rt = match tokio::runtime::Builder::new_multi_thread()
                    .enable_all()
                    .worker_threads(2)
                    .thread_name("rdp-tokio")
                    .build()
                {
                    Ok(rt) => rt,
                    Err(e) => {
                        error!("Failed to create tokio runtime for RDP server: {}", e);
                        return;
                    }
                };

                rt.block_on(async move {
                    if let Err(e) = run_rdp_server(
                        listen_addr,
                        shared_state_clone,
                        notify_clone,
                        input_tx,
                        event_clone,
                    )
                    .await
                    {
                        error!("RDP server error: {:?}", e);
                    }
                });
            })
            .map_err(|_| GpuDisplayError::Allocate)?;

        Ok(DisplayRdp {
            event,
            input_rx,
            shared_state,
            notify,
        })
    }
}

impl DisplayT for DisplayRdp {
    fn pending_events(&self) -> bool {
        // Check if there are pending input events by peeking.
        // We rely on the eventfd being signaled by the input handler.
        self.event
            .wait_timeout(std::time::Duration::from_millis(0))
            .unwrap_or(base::EventWaitResult::TimedOut)
            != base::EventWaitResult::TimedOut
    }

    fn handle_next_event(
        &mut self,
        _surface: &mut Box<dyn GpuDisplaySurface>,
    ) -> Option<GpuDisplayEvents> {
        match self.input_rx.try_recv() {
            Ok(RdpInputEvent::Keyboard(events)) => Some(GpuDisplayEvents {
                events,
                device_type: EventDeviceKind::Keyboard,
            }),
            Ok(RdpInputEvent::Mouse(events)) => Some(GpuDisplayEvents {
                events,
                device_type: EventDeviceKind::Touchscreen,
            }),
            Err(_) => None,
        }
    }

    fn create_surface(
        &mut self,
        parent_surface_id: Option<u32>,
        _surface_id: u32,
        _scanout_id: Option<u32>,
        display_params: &DisplayParameters,
        _surf_type: SurfaceType,
    ) -> GpuDisplayResult<Box<dyn GpuDisplaySurface>> {
        if parent_surface_id.is_some() {
            return Err(GpuDisplayError::Unsupported);
        }

        // Always use the GPU-configured size.
        let (width, height) = display_params.get_virtual_display_size();

        // Sync shared state so RdpDisplayHandler::size() reports the correct dimensions.
        {
            let mut state = self.shared_state.lock().unwrap();
            state.width = width;
            state.height = height;
            state.stride = width * 4;
            state.framebuffer.resize((width * height * 4) as usize, 0);
        }

        Ok(Box::new(RdpSurface {
            width,
            height,
            buffer: None,
            shared_state: self.shared_state.clone(),
            notify: self.notify.clone(),
        }))
    }

    fn set_scanout_updated_event(&mut self, event: Arc<AtomicBool>) {
        self.shared_state.lock().unwrap().scanout_updated = Some(event);
    }

    fn pending_display_size(&mut self) -> Option<(u32, u32)> {
        let state = self.shared_state.lock().unwrap();
        state.requested_resolution
    }
}

impl SysDisplayT for DisplayRdp {}

impl AsRawDescriptor for DisplayRdp {
    fn as_raw_descriptor(&self) -> RawDescriptor {
        self.event.as_raw_descriptor()
    }
}

// -- Async RDP server components --

/// Display handler for ironrdp-server. Reads framebuffer from shared state.
struct RdpDisplayHandler {
    shared_state: Arc<Mutex<RdpSharedState>>,
    notify: Arc<Notify>,
}

#[async_trait::async_trait]
impl RdpServerDisplay for RdpDisplayHandler {
    async fn size(&mut self) -> DesktopSize {
        let state = self.shared_state.lock().unwrap();
        DesktopSize {
            width: state.width as u16,
            height: state.height as u16,
        }
    }

    async fn updates(&mut self) -> anyhow::Result<Box<dyn RdpServerDisplayUpdates>> {
        Ok(Box::new(RdpDisplayUpdates {
            shared_state: self.shared_state.clone(),
            notify: self.notify.clone(),
        }))
    }

    fn request_layout(&mut self, layout: DisplayControlMonitorLayout) {
        // Extract the first monitor's dimensions as the new resolution.
        if let Some(monitor) = layout.monitors().first() {
            let (width, height) = monitor.dimensions();
            info!("RDP client requested resolution: {}x{}", width, height);
            let mut state = self.shared_state.lock().unwrap();
            state.requested_resolution = Some((width, height));
            // Signal the virtio-gpu device that display config changed.
            if let Some(ref scanout_updated) = state.scanout_updated {
                scanout_updated.store(true, Ordering::Relaxed);
            }
        }
    }
}

/// Display updates stream for ironrdp-server. Wakes on notify, reads dirty framebuffer.
struct RdpDisplayUpdates {
    shared_state: Arc<Mutex<RdpSharedState>>,
    notify: Arc<Notify>,
}

#[async_trait::async_trait]
impl RdpServerDisplayUpdates for RdpDisplayUpdates {
    async fn next_update(&mut self) -> anyhow::Result<Option<DisplayUpdate>> {
        loop {
            self.notify.notified().await;

            let state = self.shared_state.lock().unwrap();
            if !state.dirty {
                continue;
            }

            let width = state.width;
            let height = state.height;
            let stride = state.stride as usize;
            let data = Bytes::copy_from_slice(&state.framebuffer);
            drop(state);

            // Mark as clean.
            self.shared_state.lock().unwrap().dirty = false;

            let bitmap = BitmapUpdate {
                x: 0,
                y: 0,
                width: NonZeroU16::new(width as u16).unwrap_or(NonZeroU16::new(1).unwrap()),
                height: NonZeroU16::new(height as u16).unwrap_or(NonZeroU16::new(1).unwrap()),
                format: PixelFormat::XRgb32,
                data,
                stride: NonZeroUsize::new(stride).unwrap_or(NonZeroUsize::new(4).unwrap()),
            };

            return Ok(Some(DisplayUpdate::Bitmap(bitmap)));
        }
    }
}

/// Input handler for ironrdp-server. Converts RDP input events to Linux input events
/// and sends them via mpsc channel, signaling the eventfd to wake the sync poll loop.
struct RdpInputHandlerImpl {
    input_tx: mpsc::Sender<RdpInputEvent>,
    wake_event: Event,
    /// Current display width/height for absolute mouse coordinate scaling.
    shared_state: Arc<Mutex<RdpSharedState>>,
}

impl RdpInputHandlerImpl {
    fn send_and_wake(&self, event: RdpInputEvent) {
        if self.input_tx.send(event).is_ok() {
            let _ = self.wake_event.signal();
        }
    }

    fn make_syn() -> virtio_input_event {
        virtio_input_event {
            type_: EV_SYN.into(),
            code: SYN_REPORT.into(),
            value: 0.into(),
        }
    }

    fn make_key(code: u16, value: i32) -> virtio_input_event {
        virtio_input_event {
            type_: EV_KEY.into(),
            code: code.into(),
            value: value.into(),
        }
    }

    fn make_abs(code: u16, value: i32) -> virtio_input_event {
        virtio_input_event {
            type_: EV_ABS.into(),
            code: code.into(),
            value: value.into(),
        }
    }

    fn make_rel(code: u16, value: i32) -> virtio_input_event {
        virtio_input_event {
            type_: EV_REL.into(),
            code: code.into(),
            value: value.into(),
        }
    }
}

impl RdpServerInputHandler for RdpInputHandlerImpl {
    fn keyboard(&mut self, event: KeyboardEvent) {
        let events = match event {
            KeyboardEvent::Pressed { code, extended } => {
                if let Some(linux_code) = rdp_scancode_to_linux(code, extended) {
                    vec![Self::make_key(linux_code, 1), Self::make_syn()]
                } else {
                    return;
                }
            }
            KeyboardEvent::Released { code, extended } => {
                if let Some(linux_code) = rdp_scancode_to_linux(code, extended) {
                    vec![Self::make_key(linux_code, 0), Self::make_syn()]
                } else {
                    return;
                }
            }
            _ => return,
        };
        self.send_and_wake(RdpInputEvent::Keyboard(events));
    }

    fn mouse(&mut self, event: MouseEvent) {
        let events = match event {
            MouseEvent::Move { x, y } => {
                vec![
                    Self::make_abs(ABS_X, x as i32),
                    Self::make_abs(ABS_Y, y as i32),
                    Self::make_syn(),
                ]
            }
            MouseEvent::LeftPressed => {
                vec![Self::make_key(BTN_LEFT, 1), Self::make_syn()]
            }
            MouseEvent::LeftReleased => {
                vec![Self::make_key(BTN_LEFT, 0), Self::make_syn()]
            }
            MouseEvent::RightPressed => {
                vec![Self::make_key(BTN_RIGHT, 1), Self::make_syn()]
            }
            MouseEvent::RightReleased => {
                vec![Self::make_key(BTN_RIGHT, 0), Self::make_syn()]
            }
            MouseEvent::MiddlePressed => {
                vec![Self::make_key(BTN_MIDDLE, 1), Self::make_syn()]
            }
            MouseEvent::MiddleReleased => {
                vec![Self::make_key(BTN_MIDDLE, 0), Self::make_syn()]
            }
            MouseEvent::Button4Pressed => {
                vec![Self::make_key(BTN_SIDE, 1), Self::make_syn()]
            }
            MouseEvent::Button4Released => {
                vec![Self::make_key(BTN_SIDE, 0), Self::make_syn()]
            }
            MouseEvent::Button5Pressed => {
                vec![Self::make_key(BTN_EXTRA, 1), Self::make_syn()]
            }
            MouseEvent::Button5Released => {
                vec![Self::make_key(BTN_EXTRA, 0), Self::make_syn()]
            }
            MouseEvent::VerticalScroll { value } => {
                vec![Self::make_rel(REL_WHEEL, value as i32), Self::make_syn()]
            }
            MouseEvent::Scroll { x, y } => {
                let mut evts = Vec::new();
                if y != 0 {
                    evts.push(Self::make_rel(REL_WHEEL, y));
                }
                if x != 0 {
                    evts.push(Self::make_rel(REL_HWHEEL, x));
                }
                evts.push(Self::make_syn());
                evts
            }
            _ => return,
        };
        self.send_and_wake(RdpInputEvent::Mouse(events));
    }
}

/// Run the async RDP server. Listens on the given address and handles connections.
async fn run_rdp_server(
    listen_addr: SocketAddr,
    shared_state: Arc<Mutex<RdpSharedState>>,
    notify: Arc<Notify>,
    input_tx: mpsc::Sender<RdpInputEvent>,
    wake_event: Event,
) -> anyhow::Result<()> {
    info!("RDP server starting on {}", listen_addr);

    let handler = RdpInputHandlerImpl {
        input_tx,
        wake_event,
        shared_state: shared_state.clone(),
    };

    let display = RdpDisplayHandler {
        shared_state: shared_state.clone(),
        notify,
    };

    let mut server = RdpServer::builder()
        .with_addr(listen_addr)
        .with_no_security()
        .with_input_handler(handler)
        .with_display_handler(display)
        .build();

    // Set empty credentials so the no-security credential check passes.
    // Without this, the acceptor's creds is None and every connection is
    // rejected with "invalid credentials" / ServerDeniedConnection (0x204).
    server.set_credentials(Some(ironrdp_server::Credentials {
        username: String::new(),
        password: String::new(),
        domain: None,
    }));

    info!("RDP server listening on {}", listen_addr);
    server.run().await?;

    Ok(())
}
