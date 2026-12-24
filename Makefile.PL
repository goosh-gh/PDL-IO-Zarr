use strict;
use warnings;
use ExtUtils::MakeMaker;

WriteMakefile(
    NAME             => 'PDL::IO::Zarr',
    AUTHOR           => 'goosh_cpan <goosh@cpan.org>',
    VERSION_FROM     => 'lib/PDL/IO/Zarr.pm',
    ABSTRACT_FROM    => 'lib/PDL/IO/Zarr.pm',
    LICENSE          => 'perl_5',
    MIN_PERL_VERSION => '5.016',
    PREREQ_PM        => {
        'PDL'                  => '2.094',    # Test::PDL is bundled from 2.094
        'JSON::PP'             => 0,
        'IO::Compress::Gzip'   => 0,
        'IO::Uncompress::Gunzip' => 0,
        'File::Path'           => 0,
    },
    TEST_REQUIRES    => {
        'Test::More'      => '0.96',
        'Test::Exception' => 0,
    },
    META_MERGE       => {
        'meta-spec' => { version => 2 },
        prereqs => {
            runtime => {
                recommends => {
                    'Compress::Stream::Zstd' => '0.208',    # zstd codec
                    'Digest::CRC'            => '0.24',     # crc32c codec
                    'Cpanel::JSON::XS'       => 0,          # faster parsing of zarr.json
                },
            },
        },
        resources => {
            repository => { type => 'git', url => 'https://github.com/goosh-gh/PDL-IO-Zarr.git',
                            web => 'https://github.com/goosh-gh/PDL-IO-Zarr' },
        },
    },
    clean => { FILES => 'PDL-IO-Zarr-*' },
);
