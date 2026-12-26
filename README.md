# PDL::IO::Zarr

Read and write [Zarr](https://zarr.dev/) format 3 arrays as PDL ndarrays, in the layout
that Python's zarr 3.x writes and reads. Pure Perl/PDL.

Version: 0.042 (`$PDL::IO::Zarr::VERSION`).

```perl
use PDL;
use PDL::IO::Zarr qw(rzarr wzarr);

# EEG of dims (32, N): 32 channels, PDL dim 1 is time; chunks of 10 s x all channels at 500 Hz
wzarr($eeg, 'night.zarr', chunks => [32, 5000], compressor => 'gzip',
      dimension_names => ['channel', 'time'],
      attributes => { sampling_rate_hz => 500, units => 'uV' });

my $all = rzarr('night.zarr');                    # whole array
my $win = rzarr('night.zarr', ':,15000:29999');   # a time window: reads only the chunks it touches
my $z   = PDL::IO::Zarr->open('night.zarr');      # dims, chunk_dims, attributes, read($range)

# the same chunks packed into shards of 600 s: one file per shard instead of one per chunk
wzarr($eeg, 'night_sharded.zarr', chunks => [32, 5000], shards => [32, 300000], compressor => 'gzip');
```

PDL dims are the Zarr shape reversed: a Zarr array of shape `(N, 32)` is a PDL ndarray of
dims `(32, N)`, with the same bytes in memory. The options of this module (`chunks`,
`dimension_names`, read ranges) are given in PDL dim order.

The header of the ndarray (`$x->hdr`) is written as the attributes of the array, and the
attributes become the header when it is read, so units and FITS keywords are kept:

```perl
use PDL::IO::FITS;
use PDL::Transform;
my $im = rfits('image.fits');
wzarr($im, 'image.zarr');
my $t = t_fits(rzarr('image.zarr'));              # CRPIXn, CRVALn, CDELTn, CUNITn from the Zarr attributes
```

Names, dates of birth, patient numbers and file paths in the header or in `attributes`
(`PatientName`, `PatientBirthDate`, `PatientID`, `_bids_file`, ...) are masked or left out by
default, with a warning; `keep_private => 1`, or a list such as `['id']`, keeps them. The header
of a FITS file is written as it is.

See `perldoc PDL::IO::Zarr` for the options.

## Why Zarr

- A Zarr array is stored in chunks, each compressed on its own, so a time window of a long
  multichannel recording is read from the chunks it touches without reading the rest. For
  32 channels x 1 hour at 500 Hz (int16, 115.2 MB) in chunks of 10 s x 32 ch, a 30 s window
  reads in 5.2 to 5.7 ms with gzip and 0.55 to 0.80 ms uncompressed (numbers below).
- With sharding, the chunks are packed into a few files (7 instead of 361 for the hour above
  in shards of 600 s), and a window still reads only the inner chunks it touches.
- The format is an open specification: one JSON file (`zarr.json`) for the shape, type,
  chunking, codecs and attributes, and one file per chunk.
- Python's zarr reads the arrays written by this module and this module reads the arrays
  written by Python's zarr, with every element equal (tests and the 1 hour check below).
- From PDL, this module writes chunked and compressed arrays. PDL::IO::HDF5 0.762 writes a
  new dataset only with `unlimited => 1`, as one uncompressed chunk the size of the whole
  array, and has no call for compression (see "Compared with HDF5").

## What works

Checked by the tests in `t/`:

- Read arrays written by Python's zarr 3.4.2 (`t/data`, made by `tools/make_zarr_fixtures.py`)
  and compare every element: all data types (bool, int8 to int64, uint8 to uint64,
  float32/64 with NaN and inf, complex64/128), codecs `bytes` (little and big endian),
  `transpose` (2-D and a 3-D non-square permutation), `gzip`, `zstd` (with and without the
  frame checksum), `crc32c`, sharding (`sharding_indexed`: index at the end and at the
  start, with and without its `crc32c`, inner `transpose` and big endian, 3-D shards with a
  different number of inner chunks per dim, empty inner chunks and missing shard files),
  chunk keys
  `default` (`/` and `.`) and `v2`, partial edge chunks in every dim, `fill_value`
  (integer, NaN, complex) for chunks with no file, `dimension_names` and `attributes`.
- Read a range: windows that cross chunk and shard boundaries, the last partial chunk,
  negative indices, `(a)` to drop a dim; compared with slicing the whole array.
- Write and read back: the same types and codecs, edge chunks padded with the fill value,
  `skip_fill_chunks`, overwrite, 0-d arrays, uint64 fill values without rounding; sharded
  arrays with the same codecs as inner codecs and both index locations; a corrupted chunk,
  a corrupted shard index and a corrupted inner chunk are detected by `crc32c`, and a shard
  index pointing outside the file or a shard shorter than its index is reported.
- The header of an ndarray written as attributes and read back (`t/07_hdr.t`): FITS keywords
  used by `t_fits` of PDL::Transform after reading, a header from `rfits` (with and without
  Astro::FITS::Header), `attributes` given together with a header.
- Personal information masked by default and kept with `keep_private` (`t/08_private.t`):
  BIDS/DICOM keys, the EDF+ subject field, file paths.
- Non-ASCII text in attributes and `dimension_names` (`t/06_text.t`).
- Python's zarr reads what this module writes, including `zstd` with the frame checksum
  (`t/04_python_reads.t`; skipped when Python with zarr 3.x is not found, `ZARR_PYTHON`
  selects the interpreter; the `crc32c` case and the sharded cases with the default index
  need the Python package `crc32c`).

- Windows read through every chunk layout (`t/05_window_layouts.t`): 2-D and 3-D arrays of
  short, double, byte and cdouble, little and big endian, with and without `transpose`,
  shards and gzip, and a chunk with no file; windows that are exactly one chunk in every dim
  but the last (read by copying the chunk bytes), and windows that are not (offset from the
  chunk boundary, or across two chunks); compared with slicing the whole array.

The `zstd` tests are skipped when Compress::Stream::Zstd is not installed: on Linux without
it, version 0.04 passes its 960 tests with the 35 `zstd` ones skipped, with PDL 2.094, 2.104
and 2.106. On macOS, with the `zstd` ones run, version 0.04 passes its 963 tests
(MacPorts perl 5.40.4, PDL 2.106, Compress::Stream::Zstd, Cpanel::JSON::XS,
Compress::Raw::Zlib 2.226 built against MacPorts' zlib 1.4, and Python 3.14 in a venv with
zarr 3.4.2 and `crc32c`, given as `ZARR_PYTHON`).

Mutated copies of the module fail these tests: transpose permutation inverted on read or
on write, byte swap removed; for sharding, inner chunks numbered in F order on read or
written in reversed order, start-of-shard offsets not shifted by the index, the index
always read from the end, the index crc32c or its endianness ignored, the empty marker
not recognised, and inner chunks outside the array written; for the byte copy of a window,
an offset taken from the wrong start (output or chunk), the alignment or whole-chunk check
removed, the update of the result not made, the byte order or the transpose codec ignored,
and the length of one step in the last dim taken as one element.

Checked on Linux (perl 5.38, PDL 2.106, Python zarr 3.4.2) with 32 channels x 1 hour at
500 Hz of int16 (115.2 MB) from `tools/make_zarr_testdata_eeg.pl`, chunks of 10 s x 32 ch,
unsharded and in shards of 600 s, in both directions (`tools/zarr_pdl_check.pl` and
`tools/zarr_reference_check.py verify`): values equal for gzip and uncompressed arrays.
Reads of a 30 s window that crosses a shard boundary with PDL::IO::Zarr 0.03, opening the
array each time (median of 21; range over two runs):

|                    | unsharded (361 files) | shards of 600 s (7 files) |
|--------------------|-----------------------|---------------------------|
| gzip (91.1 MB)     | 5.6 ms                | 5.2 to 5.7 ms             |
| uncompressed       | 0.71 to 0.73 ms       | 0.55 to 0.80 ms           |

## Long recordings

32 channels x 10 hours at 500 Hz of int16 (1.15 GB) from
`tools/make_zarr_testdata_eeg.pl --sec 36000`, chunks of 10 s x 32 ch, written with `wzarr`
from the whole array in memory and read back (`tools/zarr_long_bench.sh`, each step in its
own process). The full read and every 30 s window (start, middle and end, median of 21, and
20 random positions, opening the array each time) gave values equal to the original. Peak
memory is that of the write step; loading the data alone takes 1122 MB on macOS and 1120 MB
on Linux, and reading the whole array with `rzarr` peaks at 1122 MB on Linux. Shards are
written one inner chunk at a time, without a string the size of a shard.

macOS (Apple Silicon, MacPorts perl 5.40.4, PDL 2.106, Cpanel::JSON::XS, Compress::Stream::Zstd):

|                             | size     | files | write   | full read | 30 s window: start to end (random) | peak memory |
|-----------------------------|----------|-------|---------|-----------|------------------------------------|-------------|
| gzip                        | 796.0 MB | 3601  | 19.51 s | 3.69 s    | 2.9 to 4.0 ms (4.0 ms)             | 1126 MB     |
| gzip, shards of 600 s       | 796.1 MB | 61    | 19.35 s | 3.61 s    | 2.9 to 4.0 ms (4.1 ms)             | 1138 MB     |
| uncompressed                | 1152 MB  | 3601  | 1.52 s  | 0.29 s    | 0.18 to 0.22 ms (0.25 ms)          | 1124 MB     |
| zstd                        | 939.8 MB | 3601  | 6.51 s  | 1.26 s    | 0.94 to 1.20 ms (1.32 ms)          | 1126 MB     |
| zstd, shards of 600 s       | 939.9 MB | 61    | 5.91 s  | 1.14 s    | 0.88 to 1.15 ms (1.22 ms)          | 1141 MB     |

Linux (perl 5.38, PDL 2.106, without Compress::Stream::Zstd):

|                             | size     | files | write   | full read | 30 s window: start to end (random) | peak memory |
|-----------------------------|----------|-------|---------|-----------|------------------------------------|-------------|
| gzip                        | 930.0 MB | 3601  | 23.16 s | 5.43 s    | 4.5 to 5.8 ms (5.8 ms)             | 1123 MB     |
| gzip, shards of 600 s       | 930.1 MB | 61    | 23.14 s | 5.25 s    | 4.7 to 6.0 ms (6.1 ms)             | 1138 MB     |
| uncompressed                | 1152 MB  | 3601  | 2.50 s  | 0.63 s    | 0.67 to 0.69 ms (0.87 ms)          | 1122 MB     |

The window read times are about those of 1 hour of the same kind of data on the same machine. `make_zarr_testdata_eeg.pl` gives
different data on the two machines (`grandom` with the same seed), so the sizes differ. It
now makes one channel at a time with autothreading off (10 h in 2.3 to 2.8 GB); the 1 hour
tables above and below were made by the earlier version, which made all channels at once,
so the same command gives other data now.

## Compared with HDF5

The same 1 hour of data, on the same Linux machine: HDF5 files written by h5py 3.16 (HDF5
2.0.0) with chunks of 10 s x 32 ch and gzip level 5, the same chunks uncompressed, and
contiguous (`tools/hdf5_reference_check.py`); PDL::IO::HDF5 0.762 (HDF5 1.10.10) writing and
reading (`tools/zarr_hdf5_compare.pl`); PDL::IO::Zarr 0.03. Every read below gave values
equal to the original. Times include opening the file (HDF5 keeps decompressed chunks of an
open dataset in a cache, so a window read again from a file left open comes from that
cache). Range over two runs; HDF5 reads as h5py / PDL::IO::HDF5.

|                                         | size     | files | write          | full read                       | 30 s window                 |
|-----------------------------------------|----------|-------|----------------|---------------------------------|-----------------------------|
| Zarr, gzip (PDL::IO::Zarr)              | 91.1 MB  | 361   | 2.35 to 2.41 s | 0.53 to 0.55 s                  | 5.6 ms                      |
| Zarr, gzip, shards of 600 s             | 91.1 MB  | 7     | 2.09 to 2.13 s | 0.51 to 0.52 s                  | 5.2 to 5.7 ms               |
| Zarr, uncompressed                      | 115.2 MB | 361   | 0.49 to 0.50 s | 0.10 to 0.23 s                  | 0.71 to 0.73 ms             |
| Zarr, uncompressed, shards of 600 s     | 115.2 MB | 7     | 0.38 s         | 0.09 to 0.14 s                  | 0.55 to 0.80 ms             |
| HDF5, chunked, gzip (h5py)              | 90.9 MB  | 1     | 1.81 to 1.84 s | 0.47 to 0.50 / 0.52 to 0.55 s   | 5.1 to 5.6 / 5.0 to 5.3 ms  |
| HDF5, chunked, uncompressed (h5py)      | 115.2 MB | 1     | 0.06 to 0.09 s | 0.05 to 0.06 / 0.15 s           | 0.50 to 0.67 / 0.45 to 0.61 ms |
| HDF5, contiguous (h5py)                 | 115.2 MB | 1     | 0.03 to 0.07 s | 0.03 to 0.05 / 0.12 to 0.13 s   | 0.38 to 0.53 / 0.30 to 0.31 ms |
| HDF5, `set($x, unlimited => 1)` (PDL::IO::HDF5) | 115.2 MB | 1 | 0.08 to 0.10 s | 0.11 s (PDL::IO::HDF5)      | 0.37 to 0.48 ms (PDL::IO::HDF5) |

With chunks and gzip, the HDF5 file and the Zarr array have the same size and about the
same window read times; h5py writes them faster (1.8 s against 2.1 to 2.4 s). Uncompressed,
a 30 s window reads in 0.55 to 0.80 ms from Zarr, 0.45 to 0.67 ms from chunked HDF5 and
0.30 to 0.53 ms from contiguous HDF5.

The same comparison on macOS (Apple Silicon, MacPorts perl 5.40.4, PDL 2.106, PDL::IO::Zarr
0.03 with Cpanel::JSON::XS, PDL::IO::HDF5 0.762, h5py 3.16 with HDF5 2.0.0, Python zarr
3.4.2), with all 8 files written and read on that machine (`tools/zarr_hdf5_bench.sh`,
the same tools and options as above). `make_zarr_testdata_eeg.pl` gives different data
there (`grandom` with the same seed), so the sizes differ from the Linux table. Python's
zarr verified the 4 Zarr arrays, and every read gave values equal to the original. Range
over two runs; HDF5 reads as h5py / PDL::IO::HDF5.

|                                         | size     | files | write          | full read                       | 30 s window                 |
|-----------------------------------------|----------|-------|----------------|---------------------------------|-----------------------------|
| Zarr, gzip (PDL::IO::Zarr)              | 79.3 MB  | 361   | 1.90 to 1.93 s | 0.34 s                          | 3.71 ms                     |
| Zarr, gzip, shards of 600 s             | 79.3 MB  | 7     | 1.83 s         | 0.33 s                          | 3.66 to 3.69 ms             |
| Zarr, uncompressed                      | 115.2 MB | 361   | 0.17 s         | 0.03 s                          | 0.21 ms                     |
| Zarr, uncompressed, shards of 600 s     | 115.2 MB | 7     | 0.10 s         | 0.02 s                          | 0.15 ms                     |
| HDF5, chunked, gzip (h5py)              | 79.3 MB  | 1     | 1.80 s         | 0.357 / 0.363 to 0.364 s        | 3.93 to 3.94 / 3.92 ms      |
| HDF5, chunked, uncompressed (h5py)      | 115.2 MB | 1     | 0.01 to 0.03 s | 0.013 / 0.019 to 0.023 s        | 0.12 / 0.13 ms              |
| HDF5, contiguous (h5py)                 | 115.2 MB | 1     | 0.01 s         | 0.008 / 0.017 to 0.019 s        | 0.10 / 0.10 to 0.11 ms      |
| HDF5, `set($x, unlimited => 1)` (PDL::IO::HDF5) | 115.2 MB | 1 | 0.02 s     | 0.017 to 0.018 s (PDL::IO::HDF5) | 0.11 ms (PDL::IO::HDF5)    |

The gzip reads of Zarr depend on the zlib that Compress::Raw::Zlib uses. In the table above
Compress::Raw::Zlib 2.226 is built against MacPorts' zlib 1.4 (`/opt/local/lib/libz.1.dylib`).
Built with the zlib source bundled in Compress::Raw::Zlib (also 1.4; no libz in `otool -L`),
one 10 s x 32 ch chunk decompressed in 1.83 ms instead of 0.85 ms, and the gzip Zarr rows
read in 7.8 to 7.9 ms (window) and 0.70 to 0.72 s (whole). On the Linux machine above,
Compress::Raw::Zlib 2.204 uses zlib-ng.

PDL::IO::HDF5 0.762, on a new dataset:

- `set($x)` fails ("Error extending dataset"): it creates contiguous storage and then calls
  `H5Dextend`, which HDF5 refuses for contiguous storage.
- `set($x, unlimited => 1)` writes the data as one chunk of the whole array's size
  (`CHUNKED (1800000, 32)` in `h5dump -p`), without compression.
- `H5Pset_deflate` and `H5Pset_filter` are not available, so compression cannot be set up
  through its low-level calls either.
- It reads the chunked gzip file written by h5py, whole and as a window with
  `get($start, $end)` (start and end in PDL dim order).

## Requirements

PDL (with Test::PDL, bundled from 2.094), JSON::PP, IO::Compress::Gzip.

Recommended, used when installed (`perl Makefile.PL` says which are missing):

| module | with it | without it |
|---|---|---|
| Compress::Stream::Zstd | the `zstd` codec, the default compressor | `zstd` cannot be read or written; the default is `gzip` |
| Digest::CRC | `crc32c` computed in C | computed in Perl: the same values, about 15 times slower (37 ms for 1 MB on Linux x86_64). The index of a shard is small; `crc32c` on the chunks themselves takes noticeably longer |
| Cpanel::JSON::XS | `zarr.json` is parsed faster | JSON::PP |

## Tools

- `tools/make_zarr_testdata_eeg.pl` - seeded pseudo-EEG (int16) as `<prefix>.raw` + `<prefix>.json`
- `tools/zarr_reference_check.py` - make a reference Zarr from it with Python's zarr, or verify one
- `tools/zarr_pdl_check.pl` - the same data read and written with PDL::IO::Zarr, with timings
- `tools/make_zarr_fixtures.py` - regenerate `t/data` with Python's zarr
- `tools/hdf5_reference_check.py` - the same data in HDF5 with h5py (chunked gzip, chunked, contiguous), with timings
- `tools/zarr_hdf5_compare.pl` - write it with PDL::IO::HDF5 and read HDF5 files with PDL::IO::HDF5, with timings
- `tools/zarr_hdf5_bench.sh` - all of the above twice, for the tables in "Compared with HDF5"
- `tools/zarr_long_bench.pl` - write, read whole and read 30 s windows of a long recording (e.g. 32 ch x 10 h), with timings, size and peak memory
- `tools/zarr_long_bench.sh` - the above for gzip, gzip with shards, none (and zstd when installed), into one file

## License

Copyright (c) 2026 by goosh_cpan. The same terms as Perl 5 itself; see `LICENSE`.
