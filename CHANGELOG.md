# Changelog

## 1.0.1 (2026-12-01)

### Fixed
- Idle CPU use dropped from about 4% to about 0% (camera asleep, overlay hidden).
  - The footer countdown no longer redraws the overlay while it is hidden.
  - A pending settings restore no longer keeps fast USB polling on while the camera sleeps.
  - The poll timer runs only at the rate needed, and not at all with no camera plugged in.

### Changed
- After the camera wakes, zoom and tracking can be re-applied up to about 2 s later than before.

## 1.0 (initial release)

- Overlay app and `obsbot` command line tool for the OBSBOT Tiny SE.
