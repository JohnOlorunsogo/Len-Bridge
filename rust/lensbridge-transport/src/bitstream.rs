//! Zero-allocation Annex-B start-code scanner and HVCC/AVCC 4-byte length-prefixed converter.
//!
//! Android `MediaCodec` emits Annex-B start-code (`00 00 01` / `00 00 00 01`) bitstreams (often
//! with non-zero `BufferInfo.offset` and OEM-dependent `CODEC_CONFIG` splitting on Samsung Exynos,
//! Qualcomm C2, and Xiaomi/Redmi MediaTek hardware encoders). Apple `VideoToolbox` requires:
//! 1. Stripped raw `VPS`/`SPS`/`PPS` parameter sets to construct `CMVideoFormatDescription`.
//! 2. Pure 4-byte big-endian HVCC/AVCC length-prefixed VCL/SEI slices inside `CMBlockBuffer`.

use crate::TransportError;
use crate::header::WireCodecId;

/// Classification of an individual H.264 (AVC) or H.265 (HEVC) NAL unit.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NalRole {
    Vps,
    Sps,
    Pps,
    IdrSlice,
    NonIdrSlice,
    Sei,
    AccessUnitDelimiter,
    Other,
}

/// Classifies a start-code-stripped NAL unit for either HEVC or AVC.
pub fn classify_nal(codec: WireCodecId, nal: &[u8]) -> NalRole {
    let Some(&first) = nal.first() else {
        return NalRole::Other;
    };
    match codec {
        WireCodecId::Hevc => {
            let nal_type = (first >> 1) & 0x3F;
            match nal_type {
                32 => NalRole::Vps,
                33 => NalRole::Sps,
                34 => NalRole::Pps,
                19 | 20 | 21 => NalRole::IdrSlice, // IDR_W_RADL, IDR_N_LP, CRA_NUT
                0..=9 | 16..=18 => NalRole::NonIdrSlice,
                35 => NalRole::AccessUnitDelimiter,
                39 | 40 => NalRole::Sei,
                _ => NalRole::Other,
            }
        }
        WireCodecId::Avc => {
            let nal_type = first & 0x1F;
            match nal_type {
                7 => NalRole::Sps,
                8 => NalRole::Pps,
                5 => NalRole::IdrSlice,
                1..=4 => NalRole::NonIdrSlice,
                6 => NalRole::Sei,
                9 => NalRole::AccessUnitDelimiter,
                _ => NalRole::Other,
            }
        }
        _ => NalRole::Other,
    }
}

/// Zero-allocation iterator scanning Annex-B `00 00 01` and `00 00 00 01` start codes.
pub struct AnnexBNalIter<'a> {
    data: &'a [u8],
    cursor: usize,
}

impl<'a> AnnexBNalIter<'a> {
    /// Creates an Annex-B NAL scanner over `data`.
    pub fn new(data: &'a [u8]) -> Self {
        let cursor = find_start_code(data, 0)
            .map(|(_, after)| after)
            .unwrap_or(data.len());
        Self { data, cursor }
    }
}

impl<'a> Iterator for AnnexBNalIter<'a> {
    type Item = &'a [u8];

    fn next(&mut self) -> Option<Self::Item> {
        while self.cursor < self.data.len() {
            let start = self.cursor;
            let (end, next_cursor) = match find_start_code(self.data, start) {
                Some((sc_pos, after_sc)) => (sc_pos, after_sc),
                None => (self.data.len(), self.data.len()),
            };
            self.cursor = next_cursor;
            if end > start {
                return Some(&self.data[start..end]);
            }
        }
        None
    }
}

#[inline]
fn find_start_code(buf: &[u8], from: usize) -> Option<(usize, usize)> {
    if buf.len() < 3 || from + 3 > buf.len() {
        return None;
    }
    let mut i = from;
    let limit = buf.len() - 2;
    while i < limit {
        if buf[i + 2] > 1 {
            i += 3;
            continue;
        }
        if buf[i] == 0 && buf[i + 1] == 0 && buf[i + 2] == 1 {
            if i > from && buf[i - 1] == 0 {
                return Some((i - 1, i + 3));
            }
            return Some((i, i + 3));
        }
        i += 1;
    }
    None
}

/// Extracted codec parameter sets ready for `CMVideoFormatDescriptionCreateFromHEVCParameterSets`
/// or `CMVideoFormatDescriptionCreateFromH264ParameterSets`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ParameterSetBundle {
    pub vps: Option<Vec<u8>>,
    pub sps: Vec<u8>,
    pub pps: Vec<u8>,
}

/// Decoded wire view of a reassembled video access unit on macOS.
#[derive(Debug, PartialEq, Eq)]
pub struct UnpackedVideoAccessUnit<'a> {
    pub parameter_sets: Option<ParameterSetBundle>,
    /// Pure 4-byte big-endian length-prefixed VCL/SEI NAL units ready for `CMBlockBuffer`.
    pub length_prefixed_nals: &'a [u8],
    pub is_idr: bool,
}

/// Stateful Annex-B -> HVCC/AVCC converter caching parameter sets across frames and reusing
/// a single scratch output buffer to avoid per-frame allocations on the Android media thread.
pub struct BitstreamConverter {
    codec: WireCodecId,
    vps: Option<Vec<u8>>,
    sps: Option<Vec<u8>>,
    pps: Option<Vec<u8>>,
    format_dirty: bool,
    scratch_out: Vec<u8>,
}

/// Metadata accompanying the converted wire slice inside [`BitstreamConverter`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ConvertedFrameMeta {
    pub is_idr: bool,
    pub is_config_only: bool,
    pub has_parameter_sets: bool,
}

impl BitstreamConverter {
    /// Creates a converter for `WireCodecId::Hevc` or `WireCodecId::Avc`.
    pub fn new(codec: WireCodecId) -> Self {
        Self {
            codec,
            vps: None,
            sps: None,
            pps: None,
            format_dirty: false,
            scratch_out: Vec::with_capacity(128 * 1024),
        }
    }

    /// Returns the active codec.
    pub fn codec(&self) -> WireCodecId {
        self.codec
    }

    /// Returns `true` when complete parameter sets (`VPS+SPS+PPS` for HEVC, `SPS+PPS` for AVC)
    /// have been cached.
    pub fn has_complete_parameter_sets(&self) -> bool {
        match self.codec {
            WireCodecId::Hevc => self.vps.is_some() && self.sps.is_some() && self.pps.is_some(),
            WireCodecId::Avc => self.sps.is_some() && self.pps.is_some(),
            _ => true,
        }
    }

    /// Converts an Android `MediaCodec` Annex-B slice into LensBridge's structured HVCC/AVCC wire
    /// representation inside the converter's reusable scratch buffer.
    ///
    /// Wire format of the returned slice:
    /// - Byte 0: `param_flags` (`bit 0 = has_vps`, `bit 1 = has_sps`, `bit 2 = has_pps`, `bit 7 = is_idr`)
    /// - For each present parameter set in `(vps, sps, pps)` order: `[len: u16 BE][raw_param_bytes]`
    /// - Remainder: zero or more `[nal_len: u32 BE][nal_bytes]` HVCC/AVCC slices (`VPS/SPS/PPS/AUD` stripped!).
    pub fn convert_annex_b<'a>(
        &'a mut self,
        annex_b: &[u8],
    ) -> Result<(ConvertedFrameMeta, &'a [u8]), TransportError> {
        let mut is_idr = false;
        let mut vcl_count = 0usize;

        // First pass: scan NALs, update VPS/SPS/PPS cache, detect IDR.
        for nal in AnnexBNalIter::new(annex_b) {
            match classify_nal(self.codec, nal) {
                NalRole::Vps => {
                    if self.vps.as_deref() != Some(nal) {
                        self.vps = Some(nal.to_vec());
                        self.format_dirty = true;
                    }
                }
                NalRole::Sps => {
                    if self.sps.as_deref() != Some(nal) {
                        self.sps = Some(nal.to_vec());
                        self.format_dirty = true;
                    }
                }
                NalRole::Pps => {
                    if self.pps.as_deref() != Some(nal) {
                        self.pps = Some(nal.to_vec());
                        self.format_dirty = true;
                    }
                }
                NalRole::IdrSlice => {
                    is_idr = true;
                    vcl_count += 1;
                }
                NalRole::NonIdrSlice => {
                    vcl_count += 1;
                }
                NalRole::Sei | NalRole::Other | NalRole::AccessUnitDelimiter => {}
            }
        }

        if vcl_count == 0 && !self.has_complete_parameter_sets() && annex_b.is_empty() {
            return Err(TransportError::EmptyBitstream);
        }

        let is_config_only = vcl_count == 0;
        let include_params =
            (is_idr || is_config_only || self.format_dirty) && self.has_complete_parameter_sets();

        self.scratch_out.clear();

        let mut param_flags = if is_idr { 0x80u8 } else { 0u8 };
        if include_params {
            if self.codec == WireCodecId::Hevc && self.vps.is_some() {
                param_flags |= 0x01;
            }
            if self.sps.is_some() {
                param_flags |= 0x02;
            }
            if self.pps.is_some() {
                param_flags |= 0x04;
            }
        }
        self.scratch_out.push(param_flags);

        if include_params {
            if (param_flags & 0x01) != 0 {
                let vps = self.vps.as_deref().unwrap();
                write_u16_prefixed(&mut self.scratch_out, vps)?;
            }
            if (param_flags & 0x02) != 0 {
                let sps = self.sps.as_deref().unwrap();
                write_u16_prefixed(&mut self.scratch_out, sps)?;
            }
            if (param_flags & 0x04) != 0 {
                let pps = self.pps.as_deref().unwrap();
                write_u16_prefixed(&mut self.scratch_out, pps)?;
            }
            if !is_config_only {
                self.format_dirty = false;
            }
        }

        // Second pass: emit 4-byte big-endian length-prefixed VCL & SEI NAL units,
        // stripping VPS/SPS/PPS and Access Unit Delimiters.
        for nal in AnnexBNalIter::new(annex_b) {
            match classify_nal(self.codec, nal) {
                NalRole::Vps | NalRole::Sps | NalRole::Pps | NalRole::AccessUnitDelimiter => {}
                NalRole::IdrSlice | NalRole::NonIdrSlice | NalRole::Sei | NalRole::Other => {
                    let len = u32::try_from(nal.len())
                        .map_err(|_| TransportError::BitstreamTooLarge)?;
                    self.scratch_out.extend_from_slice(&len.to_be_bytes());
                    self.scratch_out.extend_from_slice(nal);
                }
            }
        }

        let meta = ConvertedFrameMeta {
            is_idr,
            is_config_only,
            has_parameter_sets: include_params,
        };
        Ok((meta, &self.scratch_out))
    }
}

fn write_u16_prefixed(dst: &mut Vec<u8>, bytes: &[u8]) -> Result<(), TransportError> {
    let len = u16::try_from(bytes.len()).map_err(|_| TransportError::ParameterSetTooLarge)?;
    dst.extend_from_slice(&len.to_be_bytes());
    dst.extend_from_slice(bytes);
    Ok(())
}

/// Unpacks a reassembled video payload on macOS into optional stripped `VPS/SPS/PPS` parameter
/// sets and a zero-copy `&[u8]` slice of 4-byte length-prefixed HVCC/AVCC NAL units.
pub fn unpack_video_access_unit(wire: &[u8]) -> Result<UnpackedVideoAccessUnit<'_>, TransportError> {
    let Some(&flags) = wire.first() else {
        return Err(TransportError::EmptyBitstream);
    };
    let is_idr = (flags & 0x80) != 0;
    let mut cursor = 1usize;

    let read_param = |cur: &mut usize| -> Result<Vec<u8>, TransportError> {
        if *cur + 2 > wire.len() {
            return Err(TransportError::MalformedBitstream);
        }
        let len = u16::from_be_bytes([wire[*cur], wire[*cur + 1]]) as usize;
        *cur += 2;
        if *cur + len > wire.len() {
            return Err(TransportError::MalformedBitstream);
        }
        let out = wire[*cur..*cur + len].to_vec();
        *cur += len;
        Ok(out)
    };

    let has_any_params = (flags & 0x07) != 0;
    let parameter_sets = if has_any_params {
        let vps = if (flags & 0x01) != 0 {
            Some(read_param(&mut cursor)?)
        } else {
            None
        };
        let sps = if (flags & 0x02) != 0 {
            read_param(&mut cursor)?
        } else {
            return Err(TransportError::MalformedBitstream);
        };
        let pps = if (flags & 0x04) != 0 {
            read_param(&mut cursor)?
        } else {
            return Err(TransportError::MalformedBitstream);
        };
        Some(ParameterSetBundle { vps, sps, pps })
    } else {
        None
    };

    let length_prefixed_nals = &wire[cursor..];
    // Validate 4-byte big-endian length prefixes so VideoToolbox never sees truncated slices.
    let mut check = 0usize;
    while check < length_prefixed_nals.len() {
        if check + 4 > length_prefixed_nals.len() {
            return Err(TransportError::MalformedBitstream);
        }
        let nlen = u32::from_be_bytes([
            length_prefixed_nals[check],
            length_prefixed_nals[check + 1],
            length_prefixed_nals[check + 2],
            length_prefixed_nals[check + 3],
        ]) as usize;
        check += 4;
        if nlen == 0 || check + nlen > length_prefixed_nals.len() {
            return Err(TransportError::MalformedBitstream);
        }
        check += nlen;
    }

    Ok(UnpackedVideoAccessUnit {
        parameter_sets,
        length_prefixed_nals,
        is_idr,
    })
}
