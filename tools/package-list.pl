# Package.resolved in, a list of the packages in CycloneDX out. The image carries it, because a scanner cannot see what is inside a static program.
#
#   perl tools/package-list.pl < Package.resolved
#
# `swift package generate-sbom` leaves out the address in the names, and then trivy finds no known holes.
use strict;
undef $/;
my ($text, @packages) = (<STDIN>);
while ($text =~ m{"location"\s*:\s*"https://([^"]+?)(?:\.git)?".*?"version"\s*:\s*"([^"]+)"}gs) {
    push @packages, qq({"type":"library","bom-ref":"$1","name":"$1","version":"$2","purl":"pkg:swift/$1\@$2"});
}
my $pins = () = $text =~ /"identity"/g;
die "Found " . @packages . " of $pins packages\n" unless @packages && @packages == $pins;
print qq({"bomFormat":"CycloneDX","specVersion":"1.6","version":1,"components":[), join(",", @packages), "]}\n";
