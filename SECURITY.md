# BloodCut security

## Private reporting

Send a [private report to the repository maintainers](https://github.com/mneves75/bloodcut/security/advisories/new). Include the application version, macOS version, steps to reproduce, expected result and observed result. Use generated media. Omit personal recordings, credentials, signing material and private paths. Use the private discussion for follow-up until disclosure is coordinated.

## Local files and distribution

The app opens local files with the current user's permissions. Exports remain on the Mac unless the user chooses a synced location. Logs and window titles may disclose paths. Redact them before sharing. A local ad-hoc build is for verification. Public distribution requires a timestamped Developer ID signature, notarization, a stapled ticket and an independently verified download.

## Release incident checklist

If a signing machine is lost or release credentials are exposed, the release owner should pause distribution, record the affected versions and time range and follow these steps.

1. From a trusted device, lock the affected machine. Revoke affected GitHub and Apple sessions, tokens and keys. Review the status of the Developer ID certificate with Apple if its private key may be affected.
2. Preserve audit logs and checksums. Compare tags, commits, release assets and signing identities with the last accepted release. Review access since the earliest plausible exposure.
3. Replace affected credentials on a trusted Mac with disk encryption and screen lock enabled. Rebuild from a reviewed commit. Verify signatures, notarization and the downloaded artifact before resuming distribution.
4. Record affected versions, owner, decisions and recovery evidence privately. Coordinate any necessary notices through the repository maintainers.
