use strict;
use warnings;
use ExtUtils::MakeMaker;
use PDL::Core::Dev;

# recommended modules: everything else works without them
my @missing = grep { my $m = $_->[0]; !eval "require $m; 1" } (
    ['Compress::Stream::Zstd', 'to read and write the zstd codec (without it the default compressor is gzip)'],
    ['Digest::CRC',            'for a faster crc32c codec (without it crc32c is computed in Perl)'],
    ['Cpanel::JSON::XS',       'to parse zarr.json faster'],
);
if (@missing) {
    print "Recommended modules that are not installed:\n",
        (map { sprintf "  %-24s %s\n", @$_ } @missing),
        "PDL::IO::Zarr works without them. To install: cpan @{[map { $_->[0] } @missing]}\n\n";
}

# register the functions for help and apropos of the PDL shell (PDL 2.105 or later)
{
    package MY;
    sub postamble { PDL::Core::Dev->can('pdldoc_add') ? PDL::Core::Dev::pdldoc_add() : '' }
}

WriteMakefile(
    NAME             => 'PDL::IO::Zarr',
    AUTHOR           => 'goosh_cpan <goosh@cpan.org>',
    VERSION_FROM     => 'lib/PDL/IO/Zarr.pm',
    ABSTRACT_FROM    => 'lib/PDL/IO/Zarr.pm',
    LICENSE          => 'perl_5',
    MIN_PERL_VERSION => '5.016',
    CONFIGURE_REQUIRES => {
        'ExtUtils::MakeMaker'  => 0,
        'PDL'                  => '2.094',
    },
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
            bugtracker => { web => 'https://github.com/goosh-gh/PDL-IO-Zarr/issues' },
        },
    },
    clean => { FILES => 'PDL-IO-Zarr-*' },
);
