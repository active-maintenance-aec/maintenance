# Packages installed from GitHub rather than CRAN ----
# Sourced by deps.R, which installs them for the check workflow, and by
# make_replicate_everything.R, which declares them in replication.yml. Each entry is
# package = "owner/repo" or "owner/repo@ref", a form pak and replicateEverything both read.

# Packages that are not on CRAN, and where they live ----
github_sources <- c(
  excheckr = "acoppock/excheckr",
  interference = "szonszein/interference"
)

# Packages on CRAN whose CRAN release cannot run under the current versions of what
# it depends on, installed instead from a pinned commit of their unreleased fix ----
# Each entry is temporary and comes out when the fix reaches CRAN. DesignLibrary
# 0.1.10 builds its designers with declare_potential_outcomes(), which DeclareDesign
# 2.0.0 made defunct; the 2.0.0 rewrite on the RDrewrite branch ports them
# (blair_cooper_coppock_humphreys_2019, 2026-11-14). The deposit pass uses the same
# source, so the deposit's scripts are recorded under the code the maintained
# scripts ran under.
github_overrides <- c(
  DesignLibrary = "DeclareDesign/DesignLibrary@21ac70ae15d13db8c24ea39eea795501a8685f42"
)
github_sources <- c(github_sources, github_overrides)
