//! A desktop made of one drawn page: what the capture would hand over, on a
//! PC whose own desktop is locked or in use.

use anyhow::{Context, Result};
use od_windows_sender::capture::{self, Gpu};
use od_windows_sender::display;
use od_windows_sender::encoder::Converter;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::*;

use crate::artwork::Image;

pub const FPS: u32 = 60;

/// The page, and the part of it on screen.
pub struct Stage {
    pub gpu: Gpu,
    page: ID3D11Texture2D,
    pub screen: ID3D11Texture2D,
    converter: Converter,
    pub size: (u32, u32),
    step: u32,
}

/// Room to pan around on, in both directions.
const MARGIN: u32 = 512;

impl Stage {
    pub fn new(width: u32, height: u32) -> Result<Self> {
        let monitor = display::monitors()
            .into_iter()
            .next()
            .context("no monitor")?;
        let gpu = capture::output_gpu(&monitor.device_name)?;
        let art = Image::drawing((width + MARGIN) as usize, (height + MARGIN) as usize);
        let page = texture(&gpu, width + MARGIN, height + MARGIN, Some(&art.pixels))?;
        let screen = texture(&gpu, width, height, None)?;
        let converter = Converter::new(
            &gpu,
            width,
            height,
            width,
            height,
            FPS,
            DXGI_MODE_ROTATION_IDENTITY,
        )?;
        let mut stage = Self {
            gpu,
            page,
            screen,
            converter,
            size: (width, height),
            step: 0,
        };
        stage.pan();
        Ok(stage)
    }

    /// Move the page 11x5 px, as a brisk two-finger pan does each frame.
    pub fn pan(&mut self) {
        let bounce = |v: u32| {
            let v = v % (2 * MARGIN);
            v.min(2 * MARGIN - v)
        };
        let (left, top) = (bounce(self.step * 11), bounce(self.step * 5));
        self.step += 1;
        let from = D3D11_BOX {
            left,
            top,
            front: 0,
            right: left + self.size.0,
            bottom: top + self.size.1,
            back: 1,
        };
        unsafe {
            self.gpu.context.CopySubresourceRegion(
                &self.screen,
                0,
                0,
                0,
                0,
                &self.page,
                0,
                Some(&from),
            )
        };
    }

    /// Ink a 5x5 px piece of a stroke.
    pub fn ink(&self, x: u32, y: u32) {
        let to = D3D11_BOX {
            left: x,
            top: y,
            front: 0,
            right: x + 5,
            bottom: y + 5,
            back: 1,
        };
        let ink = [0xff14_1218u32; 25];
        unsafe {
            self.gpu.context.UpdateSubresource(
                &self.screen,
                0,
                Some(&to),
                ink.as_ptr().cast(),
                20,
                0,
            )
        };
    }

    pub fn nv12(&mut self) -> Result<ID3D11Texture2D> {
        self.converter.convert(&self.screen)
    }
}

fn texture(gpu: &Gpu, width: u32, height: u32, pixels: Option<&[u32]>) -> Result<ID3D11Texture2D> {
    let desc = D3D11_TEXTURE2D_DESC {
        Width: width,
        Height: height,
        MipLevels: 1,
        ArraySize: 1,
        Format: DXGI_FORMAT_B8G8R8A8_UNORM,
        SampleDesc: DXGI_SAMPLE_DESC {
            Count: 1,
            Quality: 0,
        },
        Usage: D3D11_USAGE_DEFAULT,
        BindFlags: (D3D11_BIND_RENDER_TARGET.0 | D3D11_BIND_SHADER_RESOURCE.0) as u32,
        CPUAccessFlags: 0,
        MiscFlags: 0,
    };
    let data = pixels.map(|p| D3D11_SUBRESOURCE_DATA {
        pSysMem: p.as_ptr().cast(),
        SysMemPitch: width * 4,
        SysMemSlicePitch: 0,
    });
    let mut out = None;
    unsafe {
        gpu.device
            .CreateTexture2D(&desc, data.as_ref().map(std::ptr::from_ref), Some(&mut out))?
    };
    out.context("no texture")
}
