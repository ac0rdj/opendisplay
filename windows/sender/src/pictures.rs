//! The two NV12 pictures the tile lane compares (`opendisplay_session::tile_lane`):
//! what the receiver has (the reference) and the newest capture, both as
//! textures the CPU reads in place. Loading one only queues a GPU copy, so a
//! frame that goes to video never waits for the CPU to read it.

use anyhow::{Context, Result};
use opendisplay_proto::tiles::{Grid, Planes};
use windows::Win32::Graphics::Direct3D11::*;

use crate::capture::Gpu;
use crate::encoder::nv12_texture;

pub struct Pictures {
    context: ID3D11DeviceContext,
    textures: [ID3D11Texture2D; 2],
    reference: usize,
    grid: Grid,
}

/// A texture mapped for reading, unmapped when dropped.
struct Mapped<'a> {
    context: &'a ID3D11DeviceContext,
    texture: &'a ID3D11Texture2D,
    data: D3D11_MAPPED_SUBRESOURCE,
}

impl<'a> Mapped<'a> {
    /// Waits for the GPU to finish what was queued for `texture`.
    fn new(context: &'a ID3D11DeviceContext, texture: &'a ID3D11Texture2D) -> Result<Self> {
        let mut data = D3D11_MAPPED_SUBRESOURCE::default();
        unsafe { context.Map(texture, 0, D3D11_MAP_READ, 0, Some(&mut data)) }
            .context("reading a picture back")?;
        Ok(Self {
            context,
            texture,
            data,
        })
    }

    fn planes(&self, grid: Grid) -> Planes<'_> {
        let pitch = self.data.RowPitch as usize;
        // SAFETY: a mapped NV12 texture is RowPitch x Height luma rows, then
        // half as many chroma rows, and stays mapped as long as `self`.
        let bytes = unsafe {
            std::slice::from_raw_parts(self.data.pData as *const u8, pitch * grid.height * 3 / 2)
        };
        Planes::pitched(bytes, grid, pitch)
    }
}

impl Drop for Mapped<'_> {
    fn drop(&mut self) {
        unsafe { self.context.Unmap(self.texture, 0) };
    }
}

impl Pictures {
    pub fn new(gpu: &Gpu, width: u32, height: u32) -> Result<Self> {
        let texture = || {
            nv12_texture(
                gpu,
                width,
                height,
                D3D11_USAGE_STAGING,
                0,
                D3D11_CPU_ACCESS_READ.0 as u32,
            )
        };
        Ok(Self {
            context: gpu.context.clone(),
            textures: [texture()?, texture()?],
            reference: 0,
            grid: Grid::new(width as usize, height as usize).context("odd picture size")?,
        })
    }

    pub fn size(&self) -> (usize, usize) {
        (self.grid.width, self.grid.height)
    }

    /// Queue `nv12` as the newest capture.
    pub fn load(&mut self, nv12: &ID3D11Texture2D) {
        unsafe {
            self.context
                .CopyResource(&self.textures[1 - self.reference], nv12)
        };
    }

    /// The newest capture is now what the receiver has.
    pub fn accept(&mut self) {
        self.reference = 1 - self.reference;
    }

    /// Read the reference and the newest capture.
    pub fn compare<T>(&self, f: impl FnOnce(Planes<'_>, Planes<'_>) -> T) -> Result<T> {
        let newest = Mapped::new(&self.context, &self.textures[1 - self.reference])?;
        let reference = Mapped::new(&self.context, &self.textures[self.reference])?;
        Ok(f(reference.planes(self.grid), newest.planes(self.grid)))
    }

    pub fn reference<T>(&self, f: impl FnOnce(Planes<'_>) -> T) -> Result<T> {
        let reference = Mapped::new(&self.context, &self.textures[self.reference])?;
        Ok(f(reference.planes(self.grid)))
    }
}
