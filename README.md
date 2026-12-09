# PDL::IO::Zarr

Read and write [Zarr](https://zarr.dev/) format 3 arrays as PDL ndarrays, in the layout
that Python's zarr 3.x writes and reads. Pure Perl/PDL.

Version: 0.02 (`$PDL::IO::Zarr::VERSION`).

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

See `perldoc PDL::IO::Zarr` for the options.

## Why Zarr

- A Zarr array is stored in chunks, each compressed on its own, so a time window of a long
  multichannel recording is read from the chunks it touches without reading the rest. For
  32 channels x 1 hour at 500 Hz (int16, 115.2 MB) in chunks of 10 s x 32 ch, a 30 s window
  reads in 6 to 7.5 ms with gzip and 1.2 to 1.5 ms uncompressed (numbers below).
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
- Python's zarr reads what this module writes, including `zstd` with the frame checksum
  (`t/04_python_reads.t`; skipped when Python with zarr 3.x is not found, `ZARR_PYTHON`
  selects the interpreter; the `crc32c` case and the sharded cases with the default index
  need the Python package `crc32c`).

The `zstd` tests are skipped when Compress::Stream::Zstd is not installed. All tests,
including `zstd` and the sharded `zstd` cases, pass on macOS (MacPorts perl 5.40, PDL 2.106,
Compress::Stream::Zstd 0.208, Python 3.14 with zarr 3.4.2); there the Python package
`crc32c` is not installed, so the `crc32c` case and the sharded cases of
`t/04_python_reads.t` are skipped.

Mutated copies of the module fail these tests: transpose permutation inverted on read or
on write, byte swap removed; for sharding, inner chunks numbered in F order on read or
written in reversed order, start-of-shard offsets not shifted by the index, the index
always read from the end, the index crc32c or its endianness ignored, the empty marker
not recognised, and inner chunks outside the array written.

Checked on Linux (perl 5.38, PDL 2.106, Python zarr 3.4.2) with 32 channels x 1 hour at
500 Hz of int16 (115.2 MB) from `tools/make_zarr_testdata_eeg.pl`, chunks of 10 s x 32 ch,
unsharded and in shards of 600 s, in both directions (`tools/zarr_pdl_check.pl` and
`tools/zarr_reference_check.py verify`): values equal for gzip and uncompressed arrays.
Reads of a 30 s window that crosses a shard boundary with PDL::IO::Zarr, opening the array
each time (median of 21; range over two runs):

|                    | unsharded (361 files) | shards of 600 s (7 files) |
|--------------------|-----------------------|---------------------------|
| gzip (91.1 MB)     | 6.1 to 7.5 ms         | 6.5 to 6.9 ms             |
| uncompressed       | 1.2 to 1.5 ms         | 2.1 to 2.2 ms             |

## Compared with HDF5

The same 1 hour of data, on the same Linux machine: HDF5 files written by h5py 3.16 (HDF5
2.0.0) with chunks of 10 s x 32 ch and gzip level 5, the same chunks uncompressed, and
contiguous (`tools/hdf5_reference_check.py`); PDL::IO::HDF5 0.762 (HDF5 1.10.10) writing and
reading (`tools/zarr_hdf5_compare.pl`). Every read below gave values equal to the original.
Times include opening the file (HDF5 keeps decompressed chunks of an open dataset in a
cache, so a window read again from a file left open comes from that cache). Range over two
runs; HDF5 reads as h5py / PDL::IO::HDF5.

|                                         | size     | files | write        | full read                 | 30 s window               |
|-----------------------------------------|----------|-------|--------------|---------------------------|---------------------------|
| Zarr, gzip (PDL::IO::Zarr)              | 91.1 MB  | 361   | 2.4 to 2.6 s | 0.66 s                    | 6.1 to 7.5 ms             |
| Zarr, gzip, shards of 600 s             | 91.1 MB  | 7     | 2.4 to 2.6 s | 0.64 s                    | 6.5 to 6.9 ms             |
| Zarr, uncompressed                      | 115.2 MB | 361   | 0.42 to 0.43 s | 0.13 s                    | 1.2 to 1.5 ms             |
| Zarr, uncompressed, shards of 600 s     | 115.2 MB | 7     | 0.38 to 0.39 s | 0.13 to 0.16 s            | 2.1 to 2.2 ms             |
| HDF5, chunked, gzip (h5py)              | 90.9 MB  | 1     | 2.35 to 2.46 s | 0.50 to 0.63 / 0.62 to 0.66 s | 5.7 to 7.0 / 6.1 to 6.7 ms |
| HDF5, chunked, uncompressed (h5py)      | 115.2 MB | 1     | 0.13 to 0.15 s | 0.06 to 0.10 / 0.16 to 0.24 s | 0.7 to 1.0 / 0.8 ms   |
| HDF5, contiguous (h5py)                 | 115.2 MB | 1     | 0.09 to 0.27 s | 0.05 to 0.08 / 0.14 to 0.17 s | 0.8 / 0.5 ms          |
| HDF5, `set($x, unlimited => 1)` (PDL::IO::HDF5) | 115.2 MB | 1 | 0.10 to 0.12 s | 0.12 to 0.14 s (PDL::IO::HDF5) | 0.45 to 0.61 ms (PDL::IO::HDF5) |

With chunks and gzip, the HDF5 file and the Zarr array have the same size and about the
same read times; uncompressed, HDF5 reads a window faster.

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

PDL (with Test::PDL, bundled from 2.094), JSON::PP, IO::Compress::Gzip. Optional:
Compress::Stream::Zstd for the `zstd` codec, Digest::CRC for `crc32c` (also for the default
shard index when writing shards; `index_crc32c => 0` writes it without).

## Tools

- `tools/make_zarr_testdata_eeg.pl` - seeded pseudo-EEG (int16) as `<prefix>.raw` + `<prefix>.json`
- `tools/zarr_reference_check.py` - make a reference Zarr from it with Python's zarr, or verify one
- `tools/zarr_pdl_check.pl` - the same data read and written with PDL::IO::Zarr, with timings
- `tools/make_zarr_fixtures.py` - regenerate `t/data` with Python's zarr
- `tools/hdf5_reference_check.py` - the same data in HDF5 with h5py (chunked gzip, chunked, contiguous), with timings
- `tools/zarr_hdf5_compare.pl` - write it with PDL::IO::HDF5 and read HDF5 files with PDL::IO::HDF5, with timings
