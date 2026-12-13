# Changelog

## 4.1.1

The engine keeps pace on a busy device, the SDK builds with Xcode 26.1, `reference.fetch()` during a long take says
so, an app can keep the Neural Engine off, each developer key opens only its own builds, and the Core's zip holds
only the framework. No change is needed in an app.

- **The engine no longer stalls on a busy device.** The SDK ships the Quran Lab Core 4.1.1-c4, as Android 4.1.2
  does. Up to 4.1.0 every step of a chunk waited for the slowest of the engine's threads to get a CPU core, and a chunk
  has hundreds of steps, so on a busy device (another app at work, the system's own jobs) a chunk could take seconds
  where it needs milliseconds. Now a step ends as soon as its work is done, and when threads keep coming late the
  engine works with fewer of them until the device is calm again. The output is the same bit for bit.
- **The SDK builds with Xcode 26.1.** Two expressions in the reference data's code were too much for the type checker
  of Swift 6.2, so 4.1.0 did not compile with Xcode 26.1.1 ("unable to type-check this expression in reasonable
  time"). Each is now built in short steps, and type-checks at once; the records are the same, byte for byte.
- **`reference.fetch()` during a long take says so.** With the build's own reference table (a config that names no
  reference pack), `fetch()` while a take kept running on the model for more than 10 seconds failed with
  `download_failed`, as if the network had failed, and an app that records without a pause got it on every try. It
  is now `session_open`: the table is installed between takes, what was downloaded is kept, and a `fetch()` after the
  take installs it at once. With the reference pack the current config names, `fetch()` never waits for a take.
- **An app can turn the Neural Engine off.** With `TajweedClientOptions(accelerator: false)` the SDK never downloads,
  compiles or tests the Neural Engine's build, never loads one prepared earlier, and runs every take on the CPU
  engine; `model.backend`, `prepareAccelerator()` and `diagnose()` read `cpu`. It is for apps whose takes all run on
  the CPU engine: `backend: .cpu` alone keeps a Session's takes there but still prepares the build in the background
  for a later `.auto` Session, as since 4.0.5. The default is unchanged: CPU first, then the accelerator.
- **Each developer key opens only its own builds.** An app whose debug build uses its development key and whose
  release build uses its production key shares one storage folder on a device. Up to 4.1.0 the SDK kept one stored
  config and one model in use per storage folder, so the release build could open a build that only the development
  key's config named (a beta build on a stable key). Now the stored config, a remembered refusal and the model in use
  are kept per key: a Client uses only its own key's config, never sends a token another key stored, and opens, tries
  and updates only its own key's model. The model files stay shared, so a build both keys use is downloaded once, and
  neither key's model is removed while the other key still uses it. A store written by 4.1.0 or before belongs to the
  key its stored token names, and that key keeps its model with no download. An install certificate issued for the
  other key is not used: the SDK attests for its own key before its first lease.
- **The Core's zip holds only the framework.** `QuranLabCore.xcframework.zip` no longer carries a `__MACOSX` folder of
  macOS file metadata beside the xcframework, as 4.0.0 to 4.1.0 did. Apps with the SDK pass App Store Connect
  validation, as they have since 4.0.2.

## 4.1.0

An update never stops a model that works, and the whole reference data. No change is needed in an app; the reference
data's new calls are additions.

- **An update never stops a model that works.** A new build of the model now downloads beside the one in use without
  touching it, and becomes the one in use only after it opened on this device: its install, an open, one chunk of
  silence and the close, run between takes and never while a model is open. The model in use keeps working
  throughout: when an update has used the Core's lease for the new build, the lease of the model in use goes back at
  once, with no network. In 4.0.x an update took the lease for the new build while the app's model was the old one,
  and the next open of that model could fail with `download_failed` ("the lease was refused by the Core").
- **A new build that does not open here is not taken.** Only a build whose own files the Core refuses after this
  device installed them, or one that ended the app twice while it was being tried, is set aside: the model in use
  stays, it is reported once, and it is not downloaded again until Quran Lab names another build. Everything else (no
  network, a refusal, a take that started, the device short of memory or locked) leaves the model in use as it is,
  with no error and no failed download, and the update is tried again later, 6 hours later when it came after its
  lease. A model whose lease can no longer be had (Quran Lab no longer serves its build) does not hold its update
  back: the new build is tried and taken without it.
- **`client.model()` never waits on the network for an update.** It moves to a downloaded update only when the
  update's lease is on the device already; otherwise it opens the model in use, and the lease is asked in the
  background between takes.
- **An install during a take waits for the take.** A download that would replace a file the open model reads is
  installed between takes, with no failed download and no retry delay; an app's call waits at most 10 seconds for a
  take to end (30 in 4.0.x).
- **Fewer lease requests.** No lease is asked for a model within 30 minutes of a good one while the one held is
  valid, an open that meets another build's lease asks the server again at most once in 30 minutes, and an update's
  failed lease requests wait on their own and never count against the model in use.
- **The Core is 4.1.0-c4.** Its clock follows Quran Lab's signed time, which the SDK hands it with every lease: a
  device whose clock runs ahead or behind no longer has a fresh lease refused, and no longer asks for leases again and
  again.
- **The whole reference data.** `model.reference?.words(surah:ayah:)`, `crossAyah(surah:ayah:)` and `names()` give
  each word of an ayah with its units, what the reference expects at each unit (shadda, qalqalah, ghunna, tafkheem),
  its madd entries with the counts allowed and accepted, and every legal form of the word at waqf and in wasl,
  with the khilaf readings. They come from a public reference file of about 1 MB that `reference.fetch()` downloads
  once; it is kept when models are removed and read with no lease and no network. `units(surah:ayah:)` is unchanged.
  The SDK never compares them with what was heard: the app's judge does.
- **How often each ayah was recited.** The daily analytics count each ayah of a measured take, per day (at most 2,000
  ayahs a day are sent), never from `reportRecited`. A take that the Neural Engine ran is measured too; when it moved
  to the CPU engine mid-take with only its last seconds replayed, it counts the ayahs it recited before the move.
- **One ayah search per take.** A take the app reports with `reportRecited` (during it, within 30 seconds after it,
  or before the next take starts) is counted from the app's range and never searched; a take with no report is
  searched once. In 4.0.x every take was searched, the reported ones too, and a report made while the search ran
  waited for it.
- **The Neural Engine's build is written readable while the device is locked** (iOS), so a compile under way when the
  learner locks the device no longer fails for it.

## 4.0.5

- **`model.sampleClips` is the build's own set.** The model's self-test clips now come with the model, right after its
  CPU files (about 0.6 MB, and a failure there leaves the model as it is). Up to 4.0.3 they came only with the Neural
  Engine's build, so on a build without one, and on every iPhone and Mac before it arrived, `model.sampleClips` were the
  three clips the SDK carries. A feedback engine's live check compares the build's own clips with its engine vectors
  (https://sdk.quranlab.ai/docs/engine), as on Android, the web and Windows and Linux. A model installed before 4.0.5
  gets them with its next install.
- **App Attest survives a flaky network.** A moment without a network, or Apple's App Attest service not answering,
  no longer leaves an install unattested for hours. The SDK tries again inside the call, in the background, and as
  soon as the network comes back, with the same App Attest key, and keeps what it still has to do across launches. For
  an app whose installs must be attested, it never asks for the model without App Attest because of such a moment, so
  they are no longer refused for it. Every other app's learners get the model at once, as before, and the SDK attests
  in the background and moves them to the attested class as soon as it can. Only a device or a process that cannot
  attest at all (no App Attest on the device, an app extension App Attest does not serve, a binary without a team) goes
  on unattested, and says why.
- **A first `model()` with no network leaves nothing waiting for the app.** When the network comes back, the SDK
  attests the install and gets its lease by itself, before the app asks again; the model's files still come with the
  app's next call.
- **A model refused for attestation is not given up.** When Quran Lab answers `lease_attestation_required`, the SDK
  attests in the background and asks again as soon as the install is attested.
- **Errors name the check Quran Lab's answer failed.** When an answer does not pass the SDK's checks,
  `error.cause.reason` is `invalid_answer` and `error.cause.errorCode` names the check (for example
  `expired_on_arrival` or `schema:base`), and the app gets `download_failed` for an answer it received, never
  `needs_connection`. `diagnose()` adds the install's attestation, the last failure of the model's access with the
  steps that led to it, and the check in `endpoints.lastFailover`.
- **Every Quran Lab server is asked when one answers with something that is not the answer,** for the attestation's
  requests too (the challenge and the token), as for the model's.
- **The first `model()` after an update from SDK 3.x installs the model.** At the first launch after an app moved
  from SDK 3.x to 4.0, `client.model()` could fail once with `model_incompatible`, and the next call worked. It now
  asks Quran Lab for the model this SDK runs and installs it in the same call.
- **`reference.units()` no longer waits while the Neural Engine's build is prepared.** In 4.0.0 to 4.0.3 a lookup in
  the reference table waited for the whole preparation (the program's decryption and Core ML's compile, 10 seconds
  to 10 minutes). Called on the main thread, it froze the app until the system ended it.
- **A lock or a switch of app during the Neural Engine's preparation is no longer a failure of the build.** A compile
  started while the device was locked always failed; it now waits until the device is unlocked and the app is in
  front. A compile under way when the device locks could end the app with a crash. 4.0.5 no longer asks the system to
  keep the app running for it, so an app the system suspends when the learner leaves it is paused before the build's
  files lock, and the compile goes on when the learner comes back. An app that keeps running in the background (for
  audio, for example) can still be ended this way until a later Quran Lab Core writes the build's files so they stay
  readable while the device is locked. A compile that the learner locking the device, or switching to another app,
  cuts short is no longer counted against the build: it starts again once the device is unlocked and the app is in
  front, and the CPU engine serves meanwhile, as always. The daily analytics count each such cut apart, by whether the
  device locked or the app left the foreground (`not_now`), never as an attempt or a failure.
- **The time limits of the Neural Engine's preparation count only the time the app runs.** A compile that the system
  paused with the app in the background no longer counts as too slow when the learner comes back.
- **What is not a failure of the build is no longer counted against it:** the Core busy with another model or take
  (4.0.1 and 4.0.2 counted it as a compile error), and a preparation that an SDK before 4.0 had under way when the
  app was updated (4.0.0 to 4.0.3 reported it as a stop of the app).
- **A shared recording keeps its last moments on iPhone.** A recording made at 8 to 24 kHz (a Bluetooth headset, or
  audio an app passes at 16 kHz) lost its last 3 to 50 ms when it was converted to 48 kHz for sharing on iOS (14.6 ms
  at 16 kHz). It is now as long as the recording itself, on iOS as on macOS.
- **A second Client no longer breaks a preparation under way.** Making a Client, or starting a second preparation,
  while the Neural Engine's build was being loaded deleted the files Core ML was reading, and the preparation failed
  and counted against the build.
- **A Mac app or tool rebuilt with another signature no longer waits at its start.** Reading the install key that
  3.1.0 to 4.0.1 kept in the login keychain could still wait on the keychain's access dialog on macOS 26 and earlier,
  with nobody there to answer it, although 4.0.2 asked for no UI. That read now runs with the keychain's user
  interaction switched off and gives up after 2 seconds; the key then lives in a file of the SDK's folder, as for any
  such process, and the login keychain is never asked again.
- **A lease no longer expires early on iOS 18.** The SDK hands the Core an id of the device's boot, so that a restart
  is told apart. On iOS 18 that id came from the boot time, which the system moves at every correction of the clock:
  the Core took each change for a restart and added the whole uptime to its clock, so a lease the app held expired
  and fresh leases were refused as expired. The SDK now keeps the id from launch to launch while the boot clock has
  not gone back, so only a real restart counts as one.
- **Licence:** the SDK and the model are now under the Quran-Lab No-Profit License 1.3 (NPL-1.3), which replaces
  NPL-1.2. NPL-1.3 forbids using the model or its outputs to train other models without Quran Lab's written
  permission, and TajweedFormer V4 and later models are used only through the SDK. The licence's Changes paragraph
  lists the rest.

## 4.0.3

- A new `TajweedClient` on the same storage folder opens the model while the app still holds a Model of a closed
  Client (4.0.2 failed `model()` with `engine_failed`, `busy`), and a take or `reference.units()` started right after
  `reference.fetch()` no longer fails with `engine_failed` (`busy`) or `reference_missing`.

## 4.0.2

- **Apps with the SDK pass App Store Connect validation.** The Core framework's `CFBundleVersion` is now a plain
  build number (`3`). In 4.0.0 and 4.0.1 it was `4.0.0-c3`, which App Store Connect refuses, so an app with the SDK
  could not be uploaded. The Core's code is unchanged.
- **The reference table reads right after `fetch()`.** On a first launch, `model.reference.units(...)` right after
  `reference.fetch()` failed with `reference_missing`: installing the table closed the model, and nothing opened it
  again. A fetch that fails now says why (`needs_connection` or `download_failed`, with its cause) instead of
  `reference_missing`.
- **An install never fails a take that has just started.** An install (the reference table, the Neural Engine's
  build, an update) between the start of a Session and its first chunk closed the model, and the take failed with
  `engine_failed`. A take now holds the model from its start, and the install waits for it to end.
- **Nothing waits for Wi-Fi.** `prefetch(unmeteredOnly:)` is gone, with no compatibility shim: `prefetch(onProgress:)`
  downloads on whatever network the device has. Every download and upload of the SDK uses any network: a first
  install, an update, another context's files, the Neural Engine's build, `prefetch()` and shared recordings. The
  system may still pause a transfer by its own settings (Low Data Mode, background limits); the SDK adds no wait of its
  own and never reads the kind of network to hold a request. `diagnose().connection` stays, as a report only. Fixes
  4.0.1, where after `prefetch()` installed the default context, a Session on another context (`c24_l256`) on mobile
  data got `model_missing` at every retry: that context's files were taken for an update, and updates waited for
  Wi-Fi. A background download that an earlier SDK left waiting for Wi-Fi is made again for any network at the first
  start.
- **`TajweedError.cause`**: what failed, as tokens (`stage`, `reason`, and when known `httpStatus`, `errorName`,
  `errorCode`), the same as the error report Quran Lab gets for it, set whether or not reports are on; nil for the
  codes that only say the app used the API wrongly. On `needs_connection`, `cause.needs` is `model` (the model files are
  not on the device yet: connect to download them) or `lease` (the model is on the device and needs Quran Lab's answer
  to open). The cause takes part in the error's equality. A Session, `prepare(options:)` or `prepareAccelerator` whose
  context's files cannot be fetched now fails as `client.model()` does: no answer at all is `needs_connection` with
  `needs` `model`, a server's answer `download_failed` (4.0.1: `model_missing`).
- **A lease that does not allow accelerator programs is not a failure.** The CPU engine runs and nothing is counted
  against the build; the preparation goes on from where it stood once a lease allows programs, and a build already
  promoted stays promoted. 4.0.1 counted it as a failure, so the Neural Engine could stay off for that build and OS
  build for good; such builds are tried again after the update.
- **On a Mac the SDK's Keychain calls never ask the user.** A command-line tool run over SSH, whose login keychain is
  locked, waited in 4.0.1 on the keychain's prompt and then failed with `storage_failed`; 4.0.2 keeps the key that marks
  the model as this install's download in a file of the SDK's folder at once, as the README describes. A signed app's
  key stays where it was, so its model is not downloaded again.
- **Sharing: a write that fails keeps the finished segments.** When the device refuses a write of a shared recording
  (a full disk), the recording ends there: its closed segments and the whole pages of the open one are kept and upload
  like any recording while sharing is on, and the take goes on. In 4.0.1 the failure reached the take and the
  recording went on with the pages that could not be written missing.
- **Under load, the SDK steps back.** Every request honours the server's `Retry-After` on a 429 and on a 503 that
  carries one, the routes a learner needs to start included. While a route waits, a call that needs it fails at once
  as the server's last answer did, without a request, and the wait outlives a restart: a new process of the app waits
  as the old one would have. After a 429, telemetry, error reports and shared-recording uploads keep what they were
  sending and wait the larger of its `Retry-After` (five minutes without one) and their next send point, doubling for
  each 429 in a row up to an hour, across restarts too; nothing is dropped for it. When Quran Lab cannot answer, the
  SDK's own retries step back further and are spread across installs, a `Retry-After` never shortens the wait, and a
  restart does not bring them sooner; a learner whose model opens never notices, and a call that cannot go on without
  a lease still asks at once unless the server asked it to wait.
- **App Attest under load.** When App Attest cannot attest now (Apple throttles an app that asks too often), the SDK
  goes on unattested, as on a device without App Attest, and asks again only after a wait that grows, never at every
  call; a shared recording waits for the attested token instead of failing. A 429 from Quran Lab on an attestation
  counts the same: the next attestation waits at least its `Retry-After` and the install goes on unattested meanwhile,
  because a new attestation costs what is short when the server sheds. 4.0.1 asked again at the next token or
  certificate, and after a server failure at every call that needed a token.
- **One request per model file.** Each model file is downloaded with one request for the whole file, written to the
  device as it arrives, and a transfer that was cut is resumed with one request for the rest, from the last byte on
  the device. A first install of the default context with the Neural Engine's build makes 11 model-file requests in
  the SDK's test, where 4.0.1 made 32 (ranges of 8 MiB one after another). On iOS the background session carries one
  transfer per file, and when the app is back the transfers still under way go on and the app waits for them, so
  nothing they fetched is fetched again (4.0.1 cancelled them). What an earlier SDK left on the device (partial files,
  the ranges it kept, transfers still under way) is completed, not started again.
- **A Client made again keeps Quran Lab's latest answer.** When an app closes its Client and makes a new one while a
  request is still on its way, the new Client keeps the newer answer. In 4.0.1 the older one could come back, so a
  learner could need a connection sooner than expected.
- **A stopped key stays stopped.** If Quran Lab stops an app's key while a request is still on its way, the late
  answer is ignored, also after a restart with no network.
- **A wait for one model file holds only that file.** When a server asks the SDK to wait before fetching one model
  file, the other files go on.
- **Download counts per model host.** To keep model downloads fast, the SDK counts per model host and day the files,
  bytes and requests it fetched there, the failures, the time to the first answer and the speed, in buckets: counts
  only, with no identifier, address or path. They are sent with the daily telemetry.

## 4.0.1

- If Quran Lab's main servers can't be reached, the SDK uses backup servers automatically. There is nothing to set.
- A faster first download: up to four files at a time, the largest first, and each file's SHA-256 made as its bytes
  arrive instead of reading the file again at the end. What is downloaded, checked or refused is unchanged.
- `TajweedClientOptions.appBuild`: the app's build number (`CFBundleVersion` when not set). The app's version and build
  go with the config request, so Quran Lab can give each release of an app the model it was built for. Both are
  cleaned by one rule on every platform, and registration sends the same cleaned version.
- When the Core cannot open the model, the error report names why (`nomem` when the device ran out of memory, with
  the message "not enough memory"; `busy`, `engine` or `arg` otherwise), so the causes of `engine_failed` can be told
  apart. A model that `client.model()` opened and could not hand out is closed, never left open.
- After a refused token, the SDK asks again once with the same challenge; a request that gets no answer waits the
  time the server asked before the next try.
- Removes model files left by other models.
- `diagnose()` gains `endpoints`, and an error report says whether its request needed a backup server.
- The error catalogue is the contract's of 2026-11-20 (the fix text of `reference_missing`); codes and messages are
  unchanged.

## 4.0.0

The model is protected. It is encrypted from Quran Lab's server to the device and runs only inside the Quran Lab Core
(`QuranLabCore.xcframework`, which SwiftPM fetches with the package), under a lease for each install. The calls of a
take stay as they were. Moving from 3.x: [docs/migrating-to-4.md](docs/migrating-to-4.md).

- **Removed: the `analytics` option**, with `TajweedClientOptions.Analytics`. The anonymous analytics (daily counts and
  durations, never audio, text, names or device identifiers) are always on. Code that sets it no longer compiles:
  delete `analytics:`.
- **Removed: the `audience` option of `TajweedClientOptions` and the `Audience` type, the guardian sheet, and the
  `guardianConfirmed:` argument of `sharing.setOn`;** code that sets them no longer compiles. Every app shows the same
  sharing sheet. Complying with children's privacy law is the app's and the app store's. A learner who said yes before
  keeps that yes and is never asked again.
- **Add the App Attest capability.** With it, an install is hardware-verified: it gets the Neural Engine and sharing
  uploads. Without it the SDK still runs, on the CPU engine only. On the Simulator, use a development key.
- **Offline.** The first `client.model()` or `client.prefetch()` needs a connection; after that the model works
  offline. When the device is online, the SDK keeps itself up to date in the background. `needs_connection` means
  the SDK needs Quran Lab to continue. A Model that is open keeps running.
- **Making the Client downloads nothing.** The model downloads only when your app calls `client.model()` or
  `client.prefetch()`. In 3.x, making the Client could download the model at launch on a device that had none; a
  later start now checks only for an update of a build the Client installed.
- **The model downloads once more after the upgrade**, encrypted, at the first `client.model()` or
  `client.prefetch()`, so that call needs a connection once.
- **Error reports.** Every error your app gets (except misuse of the API) and every failure the SDK goes on from
  reaches Quran Lab as a small anonymous report. You see them on your app's Problems page at sdk.quranlab.ai.
- **More exact error codes.** `needs_connection` only when no request got an answer; an answer from a server that
  failed is `download_failed`, with what answered in the message.
- **Recited ayahs.** The SDK counts the ayahs of each take itself; `reportRecited` is the fallback, and its new
  `outcome:` and `perAyah:` carry your app's own judgement.
- **Sharing.** Asked later and less often (never in the first 24 hours, at most three times), and a recording stays
  open up to 60 seconds between takes. There is still no developer switch.
- **Every learner is asked** and the choice is theirs: Not now, stop, or delete at any time. No app is exempt.
- **Privacy manifests** now also declare crash data (not linked to the learner, not used for tracking) and the boot
  clock, which the lease reads. Check your App Store privacy answers against them.
- **Model versions.** From V4.1 on, new model versions are published only encrypted, for SDK 4.0. SDK 3.x stops
  receiving the V4 model on 15 January 2027, 00:00 UTC.

## 3.1.5

Not released as a 3.x version: these fixes ship in 4.0.0.

Corrections to the preparation of the Neural Engine's build: a download that the network or the system stopped,
and a process that ends while the build is being prepared. One new call to prepare the build at a known point. Error
reports (contract section 24), and the right code for a server that fails. The same engine, the same model
builds and the same API as 3.1.4 otherwise.

- **Fixed: a download stopped in the middle of the CoreML package kept the Neural Engine off.** Through 3.1.4 a
  download's working file (`<stored path>.part`) was kept next to its file, which for the CoreML build is inside
  the package, and a gzip file was inflated straight into place. A download the network or the system stopped
  (the connection lost, the request timed out, the app suspended or ended) left there a file the manifest does not
  list, or a short decoded file. At the next launch the folder's check turned CoreML off for it ("... is in the
  CoreML package but not in the manifest", "... does not match the manifest"), and the promotion's download stage,
  which judged the build by that check from before the download, refused the download that had just finished it
  (`verify`). Each such refusal took one of the build's tries for that OS build. Now working files live in the
  model folder's own working folder (`.work/`), outside every package, and a decoded file is moved into place only
  once it is the manifest's file; the download stage judges the build by the files on disk after the download.
- **What an earlier download left is set right before the build is installed.** A working file an earlier SDK
  kept inside a package is moved out and the download goes on from where it stopped; an Apple file on disk that
  does not have the manifest's size and SHA-256 is deleted and downloaded again; any other file in a package that
  the manifest does not list deletes the whole package, which is then downloaded again from nothing. The folder's
  check is as strict as before: nothing the manifest does not list is ever taken, and hashes are not relaxed. A
  build that still does not verify after the download is a `verify` failure and its files are deleted at once, so
  the next attempt starts from nothing.
- **A download the network stopped, or that had no room, no longer uses up the build's tries.** It is retried
  after 1 hour, 6 hours, then every 24 hours, and never turns the Neural Engine off for good.
- **Fixed: a process that ended normally during the preparation was taken for a crash.** The compile, the first
  load and the first inference of the build run in the background of the app's process, with a mark on disk that
  a crash leaves behind. Through 3.1.4 a process that ended normally during one of them (a command-line tool that
  returned from `main`, an app quit in its first seconds) and an app the system ended in the background left the
  same mark as a crash, and a crash turns the build off for good for that model build and OS build. A second
  process of the same app that started while the first was in a stage also read the first one's mark as a crash.
  Now each process keeps its own mark under a lock the system releases when the process ends, so a stage under way
  in another process is never judged; a normal exit (`exit`, returning from `main`, the app's willTerminate, and on
  the Mac SIGINT and SIGTERM when the app left them to the system) and an end in the background are told from a
  crash. After an exit or a stop in the background the preparation goes on at the next launch from the stage it
  was at, with nothing counted (a third stop in the background in a row of one attempt counts as one failure,
  `hang`). Only a process that dies in the foreground during a stage is a crash.
- **The first launch of 3.1.5 gives these verdicts of an earlier SDK one more attempt:** a crash at the compile,
  warm-up or golden stage, and a download stage that ended with `verify`, `network` or `storage`. A golden-test
  mismatch and the other verdicts stay.
- **Added: `model.prepareAccelerator(context:again:timeout:)`.** It prepares the Neural Engine's build now (the
  download on an unmetered network, the compile, the test against the CPU engine) and returns `model.backend` when
  the build is loaded and warm, when the preparation stopped, or after `timeout` seconds (the work goes on in the
  background). At a later launch it loads and warms a build promoted before, so the next take runs on the Neural
  Engine from its first chunk. `again: true` first forgets this device's verdict on the build and prepares it from
  the start. The preparation still runs by itself as before; it belongs to the Model's `.auto` engine, so an app
  whose takes name `backend: .cpu` uses this call to have it prepared.
- **Telemetry: a failed download says why.** A download entry carries `failure_reasons` (`network`, `http`,
  `hash_mismatch`, `signature`, `storage`, `other`), by the reason of the failure as contract 24.8 names it: no
  answer or a timeout `network`; a 5xx, a 429, a refusal, a redirect or an answer that is not the file `http`; a
  manifest that does not parse `other`. A failed download of the model the network stopped or that had no room is
  now counted as failed, and so is a manifest that failed, also for want of a network; through 3.1.4 neither was
  counted, and no failure said why. An incident report of a stop says `interrupted`, or for a stop in the background
  `crash_on_last_run` with `foreground` false.
- **Error reports** (contract section 24, `sdk_4.0.0/ERRORS_40.md`, as 24.11 asks of Apple
  3.1.5): every error the app gets (every `TajweedError` but `invalid_argument`, `client_exists`, `session_open`,
  `session_closed` and `cancelled`) and the silent failures of 24.1 the SDK sees (a config, registration or token
  request that failed with an answer, a telemetry report the server refused) become one `POST /v1/issues` with
  `kind: "error"` and a closed `error` object: the stage of the cause, the reason, the HTTP status, the `NSError`
  domain and code of a request that got no answer, the engine's status, the count, `first_launch`, `first_report`,
  the model version and build, the device model, RAM tier and ABI. Not `storage_free`: the free space is read under
  the required reason E174.1, which keeps anything derived from it on the device. Never a message, a path, a URL or
  an identifier. One report per install, UTC day and signature, at most 16 a day and 32 queued, 7 days, in
  `cloud/error-reports.json`; sent at every telemetry send point (the launch's after its config) and 30 s after a
  new one while in the foreground; 202 sent, 400 or 413 dropped, anything else kept. `flags.issues: false` turns
  them off, as it does the issue reports. A failure the SDK goes on from is reported with code `none`; a call it
  makes fail is its own report, with the code the app got.
- **Fixed: a server failure was `needs_connection`.** A config that answered 5xx, 429 or a redirect, or did not
  verify, with no stored config, and a manifest or file that answered so, were `needs_connection` (Apple 3.1.4).
  They are `download_failed`, whose detail names what answered ("the server answered 503"). `needs_connection` is
  now only a call where no request got any answer and nothing of the build is on the device.
- The COpus module has an explicit module map with `COpus.h` as its one header, so apps no longer get three
  umbrella-header warnings from the package.

Tests: `DownloadAndStopTests` (the stopped download, the leftover of 3.1.4 resumed from its byte, a file in the
package that is not the downloader's, a build that still does not verify, a quit at each stage, stops in the
background, a stage under way in another process, the upgrade's verdicts, the telemetry's reasons), red on the
code of 3.1.4 first for the download stage and the normal exit during the warm-up. `ErrorReportVectorTests` replays
the contract's `vectors/errors_40.json` (the 49 code cases, the 15 queue sequences, the signatures, the telemetry
names); `ErrorReportTests` makes each failure on the stand-in server (a config that answers 503 is `download_failed`,
with the config's silent report apart, no answer at all is `needs_connection`, a manifest that answers 502, a key
store that fails, the microphone refused, the send point and its body, `flags.issues: false`, a refused telemetry
report); `ErrorCauseTests`. Written without a Mac: not compiled when this was written.

## 3.1.4

Corrections to what the SDK does with something it keeps on the device and cannot read at that moment, and to
"delete what I shared" in a process that ends. The same engine, the same model builds and the same API as 3.1.3.

Each fault below is what the code of 3.1.3 does in such a process: found by reading the code and shown by tests
on a Mac, not observed on a device.

- **Fixed: a stored answer about sharing that could not be read was taken for "never answered".** The system
  can start an app in the background while the phone is locked (to hand over finished uploads, for one), also
  before the first unlock after a restart. Files of a protected class cannot be read then: before the first
  unlock that is, by the system's default, every file of an app, and while the phone is locked the files of an
  app that protects its files completely. The SDK named no protection class for its files, so they had the
  app's. In such a process the SDK
  read the learner's stored answer, got nothing, and took that for an answer that was not there. It deleted the
  unsent recordings in the queue at that start, as recordings without a consent. And when the learner then
  opened the app and finished a take in the same process, it asked them again and wrote a fresh state over the
  stored one: a yes, a "Not now" and a final no were lost alike, with the count of the sheets shown. From this
  version an answer that is there and cannot be read is not "never answered". While it cannot be read, sharing
  is neither on nor off in that process: nothing is uploaded, nothing is deleted, nobody is asked, nothing is
  written and no session is counted, and it is read again at the next need. Only a file that is not there is
  "never answered". Whether a file is not there or cannot be read is told by the error of the one read, "no such
  file" against any other.
- **A stored answer that reads and does not parse.** It is treated the same: nothing the SDK does by itself
  writes over it, nothing is uploaded, and nobody is asked. Only the learner's own act begins a new answer over
  it: the switch, either way, or "delete what I shared". The damaged file is then kept aside under another name
  (`cloud/sharing-state.damaged-<seconds>.json`), the unsent queue is removed (under which answer its recordings
  were made is not known), and the new state has its asks used up: the SDK does not ask that install by itself
  again, and the learner's switch is the way on.
- **The learner's switch while the stored answer cannot be read.** The code of 3.1.3 held a fresh state in such
  a process, and the switch changed that state and wrote it over the stored answer: an off as a final no, an on
  as a yes, and with either the count of the sheets shown, the count of the learner's changes of mind and a note
  that a deletion was being asked were lost. Now the stored answer is not written over. An off is written down
  as a small file of its own beside it; nothing is recorded or uploaded while that file is there, and the next
  read of the answer that succeeds, in that process or the next, applies the off and removes the file (a yes the
  learner gives after that is not turned off by it). When that file cannot be written either, `setOn(false)`
  throws `storage_failed`, and the SDK records and uploads nothing more in that process. `setOn(true)` while the
  stored answer cannot be read throws `storage_failed` and changes nothing.
- **The same rule for the other things whose loss touched the learner.** Each of these was "not there" when it
  could not be read, and each is now left as it is until it reads:
  - a queued recording's stamp (the recording was deleted unsent), its item file (an uploaded recording was
    started again, and the item file written over), and, for a recording an app was killed in, its capture file,
    a segment's marker and the open segment's audio (the recording was deleted, or finished with a segment left
    out, whose audio was deleted unsent);
  - the contributor id, the device key and the recovery code, in the Keychain or, for a process without one, in
    files: a new id, key and code were made, and with a new key "delete what I shared" was signed with a key the
    server did not hold, which it answers 202 and deletes nothing. Now none is made anew and none is replaced,
    no recording begins and nothing is uploaded until they read, and a deletion is not asked: the call fails with
    `storage_failed` and changes nothing. For the Keychain only "item not found" is "not there"; every other
    answer, the one before the first unlock included, is "cannot be read";
  - the server's remembered refusal of the key or the app: a model that was still on the device was opened.
    Now no model is opened and nothing is downloaded until it reads (`storage_failed`);
  - a downloaded build's install record and its manifest: the build was deleted and downloaded again. Now it is
    neither opened nor deleted nor downloaded again until they read (`storage_failed`).
  Held is what the system does not give. Three of these files, when they were read and are not what the SDK
  writes there (damaged), go the way they went before, which is the way of a file that was deleted: a remembered
  refusal is no refusal, an install record makes the build not the Client's (deleted and downloaded again), and
  an item file is no item (its recording is one still to send).
  Left as they were, because nothing of the learner's goes with them (each is made, asked for or downloaded
  again): the token and the App Attest key marker, the config, the registration notes, the rollout bucket, the
  recommended-model note, the model's pointer files, the telemetry and report queues, the count of recordings,
  and the accelerator's verdicts.
- **The SDK's files have a protection class by name: "complete until first user authentication".** In an app
  whose own default is "complete", the SDK's files, the learner's unsent recordings among them, are kept at
  "complete until first user authentication", which is the system's default class and what a background upload
  needs: they are readable while the phone is locked after its first unlock. Named at the write: the stored
  answer and the two small files beside it, the other JSON state files of the SDK's `cloud` folder, the
  contributor's files, the registration day and the rollout bucket, every file of a queued recording, the
  install record, the manifest and the model's pointer files; the folders the SDK makes for them get the class
  when they are made. Getting the class at the next start: the model files as they are downloaded, the
  accelerator's files, the first-launch marker, and what an earlier release left.
  That walk visits the SDK's own four folders in its storage folder (`cloud`, `models`, `outbox`,
  `accelerator`) and nothing else: not the storage folder itself, and no file of the app's own that lies in it.
  A file that cannot be changed at that moment is left for the next start. The Keychain items are as they were
  (this device only, readable after the first unlock).
- **Fixed: a deletion that the process ended in was never asked again.** "Delete what I shared" noted on the
  device that a deletion was being asked before it asked the server. A process that ended before the server's
  answer left that note; the next start took it for an off and never asked the server again, so what the learner
  had shared was not deleted. Now the note is a small file of its own in the storage folder, holding that a
  deletion was asked, when, and whether its off has been written. A start that finds it turns sharing off, as
  before (once: a yes the learner gives after that stands), and asks the server again with the same
  contributor and the same device key: once per start, and once more with a fresh challenge when the server
  answers 401 `nonce_invalid` or `timestamp_invalid`. After a 202 the device's part is done (the unsent queue,
  the count of recordings, a new contributor, key and code) and the file is removed. A 429, a 5xx or no answer
  leaves it for the next start. A start that cannot read the contributor or the device key does not ask, and
  leaves it too. While the file is there, nothing is recorded for sharing and nothing is uploaded, also when the
  learner has turned sharing on again meanwhile: their yes is stored at once and takes effect when the server
  has confirmed and a new contributor is made, so that no recording belongs to a contributor whose deletion is
  being asked. A state that an earlier version stored with that note is taken over at the first read. A
  deletion the server does not take while the process lives ends as before: the call throws, nothing is left
  on the device, sharing and the queue are as they were. The request carries neither the developer key nor a
  token, as before.
- **Fixed: an upload the system still held for a recording that was gone.** On iOS a segment's upload is handed
  to the system's background session. Only the process that turned sharing off cancelled its uploads; one that
  the system still held when the next process started went on. Now, when the queue opens, every such upload
  whose recording is no longer in the queue as one to send is cancelled: it is gone, or it was made under an
  earlier consent, or the learner's answer or one of its files cannot be read. One that is cancelled for a
  recording that is still to send is sent again later.
- Tests (on the public CI's Mac runner; none ran on a phone, and no test locks a device):
  - "Cannot be read" is a switch of the tests: the SDK's read of the named file fails as the read of a protected
    file fails, the file itself is untouched. The Keychain is a stand-in kept in memory that can be locked (every
    call answered `errSecInteractionNotAllowed`); what the real Keychain answers to an add or a delete while it
    is locked was not measured. The server is the suite's stub.
  - A stored yes with an unsent recording, a stored "Not now" and a stored final no, each unreadable at the
    process's first read, then one finished session, then readable again: the file's bytes are what they were,
    the queue is whole, nobody was asked, nothing was uploaded meanwhile, and the upload goes on once it reads.
    The same for a file that does not parse, across two starts; then the learner's switch on, and off, and a
    deletion over such a file: the new state, the file kept aside with its bytes, the queue gone, nobody asked.
  - One test for each of the other items: the stamp, the item file, the capture file, the open segment's audio,
    a marker of a recording of two segments; the contributor id, the device key and the recovery code as files
    and in the stand-in Keychain (after they read again they are the same bytes, and a deletion is signed with
    the key that was there); a stored Secure Enclave key that the enclave does not give (a blob that is not this
    machine's: the stand-in for an enclave that answers "not now"); the remembered refusal; the install record
    and the manifest. For the remembered refusal, the install record and the item file a second test shows the
    damaged file going the old way.
  - The deletion: the process "ends" by leaving the first call waiting for an answer that never comes and
    opening a new server client and queue on the same storage (no process is killed). The next start asks the
    server; a third start after the 202 asks nothing; the 401 answered once with a fresh challenge; a 503, a 429
    and no answer leave the file; the state of an earlier version; a start that cannot read the device key; a
    start that cannot read the stored answer; the learner's yes while the file is there (stored, nothing recorded
    or uploaded, and after the 202 a take is recorded under a new contributor).
  - The shared case of the same situation (`sharing_off.json`, "delete, the process ends while the server is
    asked"): the stand-in server leaves only the first process's request unanswered and answers the next
    start's with 202, and sharing comes on again after that deletion is confirmed, by the rule above.
  - The upload the system still held: a real background session of the SDK's uploader on the Mac runner and a
    server on the loopback interface that takes the request and does not answer; the earlier process is the test
    starting the upload. Not shown: an app the system suspended or ended, a relaunch by the system.
  - The tests above were run first on the code of 3.1.3, with nothing but the tests' switch added to it: there
    each of them fails. What passes there are the controls (a file that is not there is "never answered"; the
    upload of a recording that is in the queue is not cancelled; a deletion the server does not take while the
    process lives leaves nothing) and the tests of a damaged file going the old way.
  - Not among those, because they test what this version adds:
    - the switch, through `client.sharing.setOn`: an off asked while the stored answer cannot be read, applied
      when it reads in the same process, and by the next start; with the deletion's file there too (the off
      applied once, the deletion still asked); with a device that stores nothing (the call throws, and no take is
      recorded for the rest of the process); an off that was applied while the device stored nothing, then a yes
      (a new start reads the yes); an on asked while the answer cannot be read (throws, nothing changed);
    - the learner's summary, which is not asked of the server while the contributor id cannot be read;
    - which paths the walk of a start visits: a storage folder with the SDK's four folders and files of the
      app's own beside them; the SDK's are visited, the others and the folder itself are not.
  - The protection class: not shown by a test. On the Mac runner every file shows "complete until first user
    authentication", whatever class its write names, so the two tests of it cannot tell this version from the
    one before and are skipped there. That the SDK's files carry the class, and that an earlier release's files
    get it at a start, can be shown only on a device, in an app whose files have another class by default.

## 3.1.3

One correction: no request of the SDK follows a redirect. The same engine, the same model builds and the same
API as 3.1.2.

- **Fixed: a redirect is never followed, on any request.** Since 3.1.0 the requests for model files refused a
  redirect (before 3.1.0 they followed one too, with the key's header: read, not run). Every other request of
  the SDK (the token and attestation calls, the config, the registration,
  telemetry, issue reports, the calls of recording sharing and of its deletion) left a redirect to the system,
  which follows one by itself and sends the request again to the address the answer names. Measured on 3.1.2
  against two test servers: to the second server the system sent the header with the developer key
  (`x-qlab-key`, on the token and attestation calls) and the header with a recording's id (`x-qlab-id`, on a
  sharing call), and with a 307 the request's body as well; it did not send the `authorization` header, which
  carries the install's token, to the other host. None of this happened with Quran Lab's servers: they never
  answered one of these requests with a redirect, so nothing was sent anywhere. From this version the SDK tells
  the system no on every request. An answer that is a redirect is a failed request, like an answer that did not
  come: it is not followed, it is never taken for a refusal of the key, and it is asked again only as the call
  asks again after any failure.
- **The one path where the system does not ask.** On iOS the segments of a shared recording are uploaded on a
  background session, and there the system follows a redirect without asking the SDK. The SDK now looks
  afterwards: an upload that the system redirected does not count as uploaded, whatever the other server
  answered. The segment stays on the device and is sent again later, to a fresh address from Quran Lab's server,
  and the host the upload ended on (the host only) is reported to Quran Lab as an issue (`upload_redirected`).
  That request carries one segment of a recording and neither the key nor a token. It cannot happen with Quran
  Lab's storage, which answers an upload directly.
- Tests (on the public CI's Mac runner; none ran on a phone):
  - On the system's real network stack, not on the stub the other tests use: the SDK's own session and two
    servers on the loopback interface. The first answers 302, then 307, with the address of the second, which is
    another host name of the same machine. For a model request, the token request (the key), the config request
    (the token), a sharing start and a segment's upload as it runs in the app: the second server is never asked,
    the first once, and the call fails.
  - The same tests on the code of 3.1.2, in one run: red for the token request, the config request and the
    sharing start, with the headers named above at the second server. Green there for the model request (refused
    since 3.1.0) and for the segment's upload in the app: 3.1.2 did not send that one on either, because the
    system does not send a body that is read from a file as a stream a second time; the call waited 30 seconds
    and failed.
  - The background upload, with a real background session of the SDK's uploader on the Mac runner and the same
    two servers: the system followed the 307 and the 302 by itself and the second server got the upload with its
    3000 bytes (and no key and no token); the uploader did not hand that on as an upload and named the host. A
    test process on a Mac is never suspended, so an upload that goes on while an app is suspended, a relaunch and
    a phone are not shown.
  - The upload queue's part runs over the stub network, where the redirect is the test making the call the
    uploader makes: the segment stays unsent, the queue asks for a fresh address and sends it again, and the
    issue carries the host only.

## 3.1.2

- **Changed: the sharing sheet and "What is shared" have the text of copy deck `2026-11-09.1` again.** Copy
  deck `2026-11-13.1` (consent `share-2026-11-09`), in eight languages. A learner who already agreed is not
  asked again, and their recordings keep the version they agreed to.
- Tests (on the public CI's Mac runner, against a stub server; none ran on a phone): the eight bundled decks are
  the published ones by their SHA-256; the sheet's strings are the deck's `sheet.who` and `what.detail`, whole, in
  each of the eight languages (checked on the strings the sheet is built from, not on a drawn sheet), and none of
  the deck's strings holds the sentence that deck `2026-11-12.1` added (the test knows that sentence by its length
  and SHA-256 per language only); an install with a stored yes under `share-2026-11-12`, under `share-2026-11-09`
  and under an app's own wording (the stored state written by the test as 3.1.1 and 3.0.1 left it) is not asked
  at start, after many sessions or after a restart, and the recordings it uploads to the stub carry the version
  it agreed to.

## 3.1.1

The sharing sheet has a new design, and two fixes from a report on real devices. No word, no consent rule and no
consent version changed; the same engine, the same model builds and the same API as 3.1.0.

### Fixed
- On a Mac, a command-line tool or any process without an application identifier downloaded the model again at
  every start: the saved install key was never found. Fixed; iPhone and iPad apps were not affected. (Such a
  process's reads of the data protection keychain answer "not found" and only its adds "missing entitlement", so
  the key it had kept in the login keychain was never looked for. Now, on a Mac, a read that finds nothing there
  or is refused looks in the login keychain before it answers that there is no key, and a key that a second read
  finds is never replaced.)

### Changed
- A take that is cancelled or finished before any audio was pushed is no longer counted as a session in the app's
  statistics. (An app that opens a session and cancels it at once, to have the model ready for its options before
  the learner starts, added one aborted session a launch. The recognizer is still made and warmed.)

### The sharing sheet has a new design
- What a learner sees: at the top the Quran Lab emblem and the name "Quran Lab", then the title and the body; one
  card with what is shared, who receives it and how to stop, each line with its icon; the hadith in a card of its
  own; the line about mistakes; in a children's app the guardian's switch. The two buttons sit in a bar at the
  bottom that does not scroll, so they are always in view: "Share my recitations", filled with the accent colour,
  and "Not now", filled with a light tint of it, of the same size, shape and type. What is shared, who receives it
  and how to stop now come before the hadith, so on an iPhone they are on the first screen with the buttons.
- Before (3.1.0): the deck's lines stacked in one font, a box with a stroke, two outlined buttons of different
  heights at the end of the scroll, and the hadith before what is shared.
- On an iPhone the sheet opens at full height with a grabber; on an iPad and on a Mac it is a centred card 480
  points wide. Arabic and Urdu sheets are laid out right to left, whatever the app's own direction, and the other
  six languages left to right. Under the buttons there are 30 points, or the bottom safe area where it is larger.
- The text is the system font at the design's sizes and weights (the title 26 points bold, the body 15.5, the
  card's lines 14.5, the buttons 16 semibold), in its own colours for light and dark mode, and it grows with the
  learner's text size (Larger Text on iOS) up to the largest accessibility size; the buttons then grow in height,
  keep their label on two lines at most, and never cut it. Nothing set on the app's own views reaches the sheet: a
  font, a weight, bold or italic, a text size, a line limit, upper case, an alignment or a placeholder redaction set
  near the app's root no longer changes how it looks (in 3.1.0 a `.fontWeight(.semibold)` or `.bold()` on the app's
  views made every line of the sheet semibold). One exception: `.monospacedDigit()`, which SwiftUI gives no way to
  undo, still gives the digits of the hadith's reference equal widths. The system's Bold Text setting still applies.
- What a theme still changes. `SharingTheme` keeps its fields and its initialiser, so an app that themes the sheet
  compiles as before. `accent` (by default the app's accent colour, as before) fills the share button and the
  switch, and the tint of "Not now", of the emblem and of the hadith's card comes from it. The share button's
  label is white, or near black where white cannot be read on the accent; the "Not now" label and the icons are in
  the accent, or in the text colour where the accent cannot be read on the tint or the card. "Read" means 3 to 1,
  as the system's own buttons have (so the system's blue gets a white label and blue icons), and 4.5 to 1 when the
  learner has turned on Increase Contrast. The running text never takes the accent and keeps 4.5 to 1.
  `background`, `text` and `secondaryText` replace the sheet's own colours, and the cards, the dividers and the
  body text follow them. `cornerRadius` sets the buttons' radius and scales the others with it. `titleFont` and
  `bodyFont` replace the title's and the running text's font. A theme does not change the order, hide a line, or
  change or hide the name at the top.
- The thank-you and the settings views take the same colours and type; what they hold is unchanged.
- Fixed (since 3.0): in Arabic and Urdu a line that begins with Latin letters was laid out as a left to right
  paragraph: who receives the recordings (the sheet's line that starts with the name Quran Lab, in both
  languages) and, in Urdu, the line shown when deleting fails without a network. Read from the right, the name came
  at the end of the line's first row and the full stop on the wrong side. Every text of the sheet, the thank-you
  and the settings now takes its direction from the deck, whatever its first letter. A screen reader reads the
  same words as before.
- The SDK's own presentations (the sheet it shows by itself, `.quranLabSharing(client)`,
  `SharingConsentViewController`) ask iOS for the large detent and the design's corner radius on an iPhone and a
  480 point card on an iPad; `SharingConsentViewControllerMac` asks for 480 by 680 points.
- Unchanged: every word (copy deck `2026-11-12.1` in eight languages), the consent version `share-2026-11-12`,
  when and how often the sheet is shown, and what each button records.

### Tests
The tests below run on the public CI's Mac runner; the sheet is drawn by SwiftUI on that Mac, not on an iPhone.
Not run on a device: the large detent and the corner radius of the iPhone sheet, the switch's colour, and the text
size, Bold Text and Increase Contrast read from the device.
- The install key in the Mac runner's real Keychain, from the test process (a process without an application
  identifier): its data protection keychain answered a read of a missing item with -25300 (errSecItemNotFound) and
  an add with -34018 (errSecMissingEntitlement); a key one start keeps is the key the next start finds, and a create
  after a read that missed it gives that key back (both failed on 3.1.0's rule). The key store's decision for every
  answer of either keychain, on macOS and on iOS, over a stand-in for the two keychains.
- A take cancelled or finished without audio (pushed, of empty buffers, or a microphone that gave nothing) records
  nothing and is not a finished session for the sharing ask; a take with one buffer of audio and then cancelled is a
  session and aborted, as before.
- Every line of the sheet is drawn whole, as the deck file has it, in each of the eight languages, in the first
  ask, the re-ask and the guardian's variant, and the name is at the top (also with a theme that sets every field
  and with the app's own wording). The 3.1.0 test of the deck's lines is unchanged and passes.
- The two buttons have the same width and height in every language, at the default and the largest text size, on
  a 390 and a 320 point wide phone; 52 points high (one line) at the default size, and never more than two lines of
  a label.
- In the guardian's variant the share button cannot be tapped until the switch is on; clicking the switch enables
  it and clicking it again disables it; "Not now" always can.
- The layout direction follows the deck, also in an app laid out the other way, and every text of every deck (the
  sheet, the thank-you, the settings, the plural forms) is a paragraph in the deck's direction, as Core Text
  resolves the string the views draw.
- Under the buttons: 30 points to the sheet's edge without a safe area and the safe area where it is larger.
- Nothing of the scrolled column is drawn in the grabber's band at the top of the phone sheet (its pixels, light
  and dark).
- The sheet drawn inside each of 22 modifiers an app may set on its views is the same, pixel for pixel, as without
  them.
- The colours: the design's tokens in light and dark mode, the tint and the label on the accent as the design
  derives them; the running text at 4.5 to 1; the labels and icons at 3 to 1, or 4.5 with Increase Contrast, with
  the system's blue (a white label and blue icons in light and dark mode; near black and the text colour with
  Increase Contrast), a yellow accent (near black, the text colour) and the design's teal.

## 3.1.0

A model comes from Quran Lab's server, through the Client, and in no other way. The same change in the Android,
Apple, web and C SDKs, and one sentence more on the sharing sheet. The same engine and the same model builds as
3.0.1.

### Removed: opening a model folder the app supplies
- `TajweedModel.open(_:)` is removed, and the Client no longer looks for a model in the app bundle
  (`QuranLabModels/<model id>/`). A model comes from Quran Lab's server through the Client.
- Why: the model is Quran Lab's to deliver, verify and update; an app that carries its own copy cannot be told of
  a newer or a withdrawn build.
- What replaces it: `client.model()` downloads the model on first use, verifies it, opens it and warms it, and
  `client.prefetch()` downloads it ahead of use.
- Migration: replace `try await TajweedModel.open(folder)` with `try await client.model()` on a
  `TajweedClient(key:)`, and take the model folder out of the app's resources. An app that still calls the removed
  function does not compile.

### Changed: the Client opens only a build it downloaded itself
- The Client marks every build it downloads with a record that is bound to the device: the record's key lives in
  the Keychain (this device only, readable after first unlock), not among the app's files. A model folder in the
  Client's storage without a valid record (put there in advance, or copied from another device) is not opened and
  none of its files is reused: it is deleted, and the build is downloaded.
- An install that updates from 3.0 downloads its model once more at the first launch after the update, because the
  model that 3.0 downloaded has no record. Without a connection at that launch `client.model()` throws
  `needs_connection`, and the download happens at the next call with a connection.
- After that download a learner without a connection keeps working, as before. An interrupted download resumes
  where it stopped.
- When the Keychain does not answer (for example before the first unlock after a restart), `client.model()` and
  `client.prefetch()` throw `storage_failed`; nothing is opened, deleted or downloaded, and the next call tries
  again.
- On a Mac, an app without a provisioning profile (an unsigned or ad hoc signed binary, a command line tool) is
  refused by that keychain; there, and only there, the key lives in the Mac's login keychain, in an item named for
  the app's bundle id. It is not among the app's files, and it can travel to another Mac with the keychain.

### Changed: model files are requested with the install's token
- Every request for a model file (the manifest, every file, every range of a file) carries the install's token
  beside the developer key. The SDK has the token before its first model request, attested where the system
  supports App Attest. When the download server answers `invalid_token` the SDK renews the token once and repeats
  the request once. A model request never follows a redirect.
- New answers of the download server, each with its own words: `server_rejected` with the reason
  `model_attestation_required` (the install could not be confirmed where Quran Lab asks for that; never for a
  development key) or `model_not_allowed` (model files are switched off for the platform), and `download_failed`
  when Quran Lab's daily limit for model downloads is reached (try again later; the SDK does not repeat the request
  in a loop). None of them stops a model that is already on the device.

### Changed: a refused key or app does not run the model, and the model is removed
- When Quran Lab refuses the key or the app (a revoked key, a paused or blocked app), the SDK stops running the
  model and removes the downloaded model from the device. Once the key is accepted again the model is downloaded
  again.
- The refusals that do this say why: a key that is revoked or that Quran Lab never issued, a key of another app
  or of the wrong type, an app that is blocked by Quran Lab or paused by its developer, an account without access.
  `client.model()` and `client.prefetch()` throw the refusal's error (`invalid_key`, or `server_rejected` with its
  reason) and open no model. The refusal is remembered on the device, so a launch without a network stays
  refused. Until 3.0.1 a refusal stopped the network calls of the launch and nothing else.
- What is removed: every model build the SDK holds, with its partial downloads and the Core ML packages in the
  build folders (what `client.removeModels()` removes), in the call that received the refusal. The learner's
  sharing choice and the recordings that are not sent yet stay. When a file cannot be removed the SDK tries again
  at every start; the app gets the refusal's error, never an error about the removal. What the system cached by
  itself is not the SDK's to remove: the compiled form that Core ML keeps for the Neural Engine of a package the
  SDK loaded stays until the system drops it.
- A Model that is already open when the refusal arrives keeps running until the app closes it; its files are
  removed when it is closed, or at the next start.
- Not a refusal, and a model on the device keeps running and stays: no network, a timeout, a failure of the
  server, a rate limit, a network that Quran Lab does not serve, `sdk_too_old`, and every answer that names no
  reason.
- The words of `app_blocked` now say both cases: blocked by Quran Lab, or paused by its developer on the app's
  page. The fix of `model_missing` no longer speaks of opening a folder.

### The sharing sheet
- **Changed: the sharing sheet and "What is shared" now say that no human ever listens to your recordings:
  only software learns from them.** Copy deck `2026-11-12.1` (consent `share-2026-11-12`) in eight languages. A
  learner who already agreed is not asked again, and their recordings keep the version they agreed to.

### Tests
The tests below run on the public CI's Mac runner against a stub server; those that open a model use a small test
model (not a released model build) and a stand-in engine. The device's key store is a stand-in in memory in every
test: no test touches a real Keychain. Where App Attest is needed it is a stand-in too. None of them ran on a
phone or against Quran Lab's servers.
- The sharing deck: the eight bundled decks are the published ones byte for byte; the line about who receives the
  recordings and "What is shared" are the deck's own text, whole, in each of the eight languages (checked on the
  strings the sheet is built from and on the sheet's source, not on a drawn sheet); an install with a stored yes
  under `share-2026-11-09` (the state written by the test as SDK 3.0.1 left it) is not asked at start, after many
  sessions or after a restart, and the recordings it uploads to the stub carry `share-2026-11-09`.
- The install record: a storage filled in advance exactly as a real download leaves it (without a record, with the
  record of another device, on a device without a key, with a record of another build) is not opened and is
  replaced by a download; a real download and then a relaunch opens with no request for a file, also without a
  network; an interrupted download resumes (the stub fails one file, and the test writes the first bytes of that
  file as a broken transfer leaves them), and the same folder on another device does not; the two ways the key
  store can fail (the stand-in is told to have no key, or to fail); the record is written before the first file is
  asked for; the update from 3.0, with and without a connection (a 3.1.0 download with its record taken away
  stands for what 3.0 left).
- Model requests: the exact headers of the manifest request and of every range request; the token is in hand
  before the first of them, the attested one with the stand-in for App Attest; the renewal on `invalid_token`,
  once; no redirect is followed.
- The refused Client: every case of the vector the four SDKs share (`model_gate.json`, 32 answers of the API and of
  the download server), with a model on the device and without one; a relaunch without a network stays refused; an
  accepting answer ends it; a refusal of a model request is not ended by an answer of the API; a Model that is
  open keeps running.
- The removal: a refusal with a downloaded model on the device leaves no model file and no install record when
  the call returns, also in the middle of a download; the remembered refusal and the device key stay, and so do a
  stored sharing state and a stand-in file in the upload queue's folder that stands for a recording not sent yet
  (no real recording is queued in this test); an answer that is not a refusal removes nothing; after the accepting
  answer every file of the build is asked for again; the files of an open Model go when it is closed; a removal
  that fails (made to fail by a switch of the test, not by a real storage error) is tried again at the next
  start; a start without a network that finds a remembered refusal and model files, put back by the test, removes
  them first.
- No public declaration takes a model, a base URL, a trusted key, a verifier or a transport (read from the
  sources).

## 3.0.1

One fix for sharing and two for `diagnose()`. The same engine and the same model builds as 3.0.0, and nothing to
change in an app's code.

### Sharing: off means off, whatever was being uploaded
- What was wrong, since 2.0.0: when a learner turned sharing off, or deleted what they shared, while a segment of
  a recording was being uploaded, that upload was not cancelled. The rest of the segment still went to Quran Lab's
  storage after the call had returned: at most the remainder of one segment (a segment holds 10 to 60 s of audio;
  60 s is 1.44 MB at the top bitrate). Nothing followed it: no further segment, no further request, and the unsent
  queue was deleted from the device as documented. In production the sharing sheet has been on for iOS and macOS
  only, so this SDK is the one whose learners could share.
- How it was found: after 3.0.0 was released, by the test of the situations the four TajweedFormer SDKs share
  (`sharing_off.json`: a server that holds a segment upload, the start of an upload, a batch of upload URLs or the
  take list in flight, while the learner turns sharing off or deletes; 12 situations, 20 runs each). With a
  segment in flight, audio left after the call in 60 of 60 runs: up to 275,412 bytes of a 279,508 byte segment.
- Fixed: every request of an upload is cancelled the moment sharing goes off (the start of the upload, the upload
  URLs, each segment, the take list, the wait for a token, and on iOS the uploads of the background session), and
  the upload checks that sharing is still on before every request and after every answer. After `setOn(false)` or
  `delete()` has returned, the request in flight is cancelled and the SDK hands nothing more to the system. What
  the system had already buffered for the connection may still go out, and that can be the whole segment that
  was being sent; nothing after it is sent. In the test, against a local stub, 0 bytes more arrived. Measured
  on a phone of another platform (Android 11), the system's buffer held 2,220,032 bytes when the request was
  ended, which is more than one segment; the buffer of iOS and macOS is not measured.
- `setOn(false)` returns within 3 s whatever the network does, and turning sharing on again works at once. Until
  now a request that hung kept the queue busy, and the next recording waited behind it for up to 30 s.
- `delete()` stops the queue before it asks the server. Until now it asked first, and segments could still be
  sent while the server was deleting. As before in this SDK, a delete the server accepted turns sharing off (the
  learner turns it on again with the switch, and is not asked again); a delete the server did not take throws and
  changes nothing: sharing stays on, nothing on the device is deleted, and the queue goes on.
- A take list that had not been sent when sharing went off is deleted with it. Until now its file (the start and
  the gap of each take, no audio) stayed in the folder of the uploaded recording.

### Sharing: a recording made before an off is never uploaded later
- What was wrong, since 2.0.0: turning sharing off deletes the unsent queue, and nothing else kept those recordings
  from being sent. When the process ended after the off was saved and before the queue was deleted, or a recording
  could not be deleted, the recordings stayed on the device; the next launch took them back into the queue, and
  when sharing was turned on again they were uploaded. The fault needed all of: sharing turned off (or a deletion),
  the process ending before the queue was deleted or a recording that could not be deleted, and sharing turned on
  again.
- What the test saw (the restart cases of `sharing_off.json`: nine recordings in the queue, the deletes made to
  fail, a new process on the same storage, sharing on again): before this fix all nine were uploaded whole, 18
  requests and 88,529 bytes of audio in a run, and a launch with sharing off deleted none of them.
- Fixed: the learner's answer carries a count of their changes of mind (sharing on, sharing off, an accepted
  deletion), written in the same write as the answer, and every recording is stamped with the count it was begun
  under, on the device only. A recording with another count, and every unsent recording while the learner's yes is
  not in force, is never taken into the queue and is deleted when the SDK starts and before every upload pass; one
  that cannot be deleted yet is tried again. A pause of sharing by Quran Lab's config is not the learner's no and
  keeps the queue. A queue left by an earlier SDK is uploaded as before while sharing stays on.
- `delete()` writes on the device that a deletion is being asked before it asks the server. A process that ends
  before the answer is written finds that at its next launch and turns sharing off. When the device cannot store
  the off (a full disk), the server is asked all the same, and the off is stored as soon as the device can. One
  case remains and is accepted: the device stored that a deletion was being asked, the server did not take the
  deletion, the write that puts the earlier state back failed, and the process ended before a retry succeeded.
  Sharing is then off at the next launch, and nothing is uploaded; the learner turns sharing on again with the
  switch and is not asked again.

### `diagnose()`
- `backend` is what a Session with the default options would run on now, for the model's default context: a
  promoted CoreML build reads `accelerator`, its name, `promoted`, with or without an open Model; a build that was
  set aside reads `cpu`, `demoted`, with its reason. Until now it was the Backend of the engine of the Model's last
  Session, so after a Session on the CPU engine or in another context a promoted build read as `cpu`; and without
  an open Model it was always `cpu`.
- `scripts/prove-on-mac.sh`: the summary's line about the SDK is made from the last `diagnose()` of the run, the
  one step 6 prints. It was made from the first, so the two could disagree when the newest release changed while
  the run went on.

## 3.0.0

A breaking release. The SDK is an inference engine: audio in, the model's output out (every head of the network,
and what the model heard), and nothing derived from a known text. The scorer and the tajweed settings are removed,
and the public API is five types with the same names in the four TajweedFormer SDKs. What to change in an app, and
what an app that showed verdicts builds itself: [docs/migrating-to-3.md](docs/migrating-to-3.md). The whole public
surface: [docs/api.md](docs/api.md).

A 3.x SDK runs only model builds made for it; the 2.x builds stay with SDK 2.x.

### Removed
- Scoring: `score(surah:ayah:)`, `TajweedResult` and its sites, madd, qalqalah, gemination and word verdicts,
  `TajweedOptions`, presets, per-class overrides, word levels, and the tajweed settings of the signed config.
- The 2.x entry points: `QuranLab.configure`, `TajweedRecognizer`, `TajweedModel.load()`, `Contributions`,
  `RecognizerError`, and every other public type that is not in docs/api.md. The public surface went from 738
  declarations in 115 types to 247 in 46 (the 23 named types, their nested value types and the sharing views).

### The API
- `TajweedClient(key:)`: one per process (`client_exists` for a second one). `client.model()` downloads the model
  once, verifies it, opens and warms it; `client.model(version:)` asks for a model version. `client.prefetch`
  (resumable, with progress, optionally on unmetered networks only), `client.storage`, `client.removeModels()`.
- `TajweedModel`: `version`, `build`, `contexts`, `defaultContext`, `tokens`, `sampleClips`, `backend`, and two files
  of the model as data for an app's own judge: `calibration` (the thresholds and weights Quran Lab measured; never
  applied by the SDK) and `reference` (the expected units of every ayah; downloaded only by `reference.fetch()`).
- `TajweedSession`, one take: `model.listen()` asks for the microphone and captures at the device's rate;
  `model.listen(from:)` runs a sample clip or your samples through the same path; `model.session()` takes pushed
  audio. `chunks` (each with its `heads` and the `decoded` layer of the take so far), `events`, `finish()` (the
  take's `TajweedHeads`), `cancel()`.
- Events: `speechStarted`, `speechEnded`, `interrupted`, `resumed`, `backendChanged`, and `ended` with its reason
  (`silence`, `background`, `interrupted`, `sourceEnd`, `limit`, `error`). `endOnSilenceMs` finishes a take by
  itself after silence. `decoded.settled` says how many tokens will not change; `isFinal` marks the last chunk.
- `TajweedError`: one error type with a stable `code` (26 codes, the same in the four SDKs), `message`, `fix` and
  `docs`. New situations have their own codes: `needs_connection` (a first run without a network),
  `model_unavailable` (Quran Lab has no model build for this SDK version yet), `session_open`, `client_exists`,
  `runtime_unsupported` (a processor the SDK does not run on: an Intel Mac, the x86_64 simulator),
  `network_not_permitted` (the app may not use the network).
- A refusal says what to do. When Quran Lab refuses the app with a reason it names (the account has no access yet,
  the key is of another type, the key is not for this app id, the app is blocked, and three more), the error is
  `server_rejected` with that reason's own message and fix; any other refusal names the server's code. The answer's
  `reason` is read first: a key that belongs to another app, a key of another type and an identifier that is not on
  the key arrive as a refused key (401) with the check named in `reason`, and the error is `server_rejected` with
  that check's message and fix ("This key belongs to another app"), not `invalid_key`.
- `client.diagnose()`: one report of where the SDK stands, safe to paste into an issue. Its `connection` is
  `unmetered`, `metered`, `none` or `unknown`, and `prefetch(unmeteredOnly: true)` follows it: it downloads on
  `unmetered` and `unknown` and does nothing on `metered` and `none`.

### Models
- A model has a version and a folder is a build of it. The signed manifest carries the version; the build id is the
  first 40 hex digits of the SHA-256 of the manifest. A manifest without a version (a 2.x build) verifies and is
  refused (`model_incompatible`). Telemetry and incident reports name the version and the build.
- The Neural Engine's build is promoted by a golden test on raw outputs: per CTC head the greedy tokens and the
  distance of the log-probabilities, and the mean difference of the attribute heads' probabilities, against the CPU
  engine, within the tolerance the signed manifest gives the build (tokens only without one).
- The context a Session runs: `TajweedSessionOptions.context`, else the signed config's `inference.context`, else
  the model's default.
- The Neural Engine's build is the fp16 CoreML build (`coreml`), as in 2.x. The compact build (`coreml-compact`, a
  delta of 1.7 MB against the CPU weights already there, where the fp16 build's is 76.1 MB) is named per Session,
  `TajweedSessionOptions(backend: .coremlCompact)`, in place of 2.x's `compactCoreML` option; a device does not try
  it on its own. A folder may hold both builds; installing one no longer deletes the other.
- Speech and silence come from the model's own output, one rule for the events, `chunk.speech` and the telemetry: a
  40 ms frame is speech when `log_probs` or `timing_log_probs` hears a sound on it, so a held vowel is speech. The
  SDK computes the timing head on every take and hands it out only when it is selected. `speechEnded` comes when the
  window (`endOnSilenceMs`, else 1500 ms) has passed after the last such frame. `endOnSilenceMs` takes 500 to 60000.

### Bounds
- A take holds at most 20 minutes of audio; at the limit it ends by itself with `ended(.limit)`, its Heads kept.
- At most 256 chunks and 64 events wait for the app; when it reads late, the oldest waiting ones are dropped (the
  last chunk and `ended` never), and `diagnose().droppedChunks` counts them. `finish()` returns the whole take.

### Telemetry
- Per model version, build, context and backend: takes, audio, speech and silence, tokens per head, compute time.
  Everything derived from scoring is gone. Two calls report what only the app knows:
  `session.reportRecited(surah:ayahFrom:ayahTo:)` and `client.analytics.reportChecks(rule:checked:flagged:)`.

### Sharing recitations
- Reached through `client.sharing`. The rules are unchanged: Quran Lab decides per app, the learner is asked at most
  three times, a yes is never asked again, and a learner keeps the consent version they agreed to.
- Takes in a row share one recording. A shared recording stays open after a take for a few seconds (3 s; the signed
  config's `flags.share_join_ms`, 0 to 10000 ms, 0 never joins), and a take that starts in that time at the same
  input rate continues the same Ogg stream: no new headers, the encoder keeps its state, and the pause between the
  takes gets no audio. A recording of two or more takes sends where each take starts and the pause before it
  (`POST /v1/uploads/{id}/takes`) after its last segment. A take list the server refuses with 400 is kept and tried
  again on the outbox's backoff until it is accepted, sharing goes off or seven days pass.
- `client.sharing.feed(_:sampleRate:)`, for apps that capture audio themselves outside takes: the last second of
  what is fed goes in front of the next take's recording and up to half a second after a take, so a recitation is
  not clipped at a take's edges. Kept in memory only, one second at most; dropped at once without the learner's yes.
  After every take the recording waits for that half second until 1.5 s after the take's end, also when no take can
  join it any more; what is fed later goes in front of the next take. In that time only fed audio is recorded: with
  `listen()` the microphone is closed when the take ends.
- A recording never holds more than 20 minutes of audio: it closes there, also inside a take, and the take goes on
  in a new recording. A take that starts with 30 s or less of room is held in memory until it ends, and joins only
  when it fits.
- The session JSON of a recording carries `take_seq` (the install's count of shared recordings) and `gap_ms_prev`
  (the time since the previous one, rounded to 100 ms, left out above an hour). No identifier, no wall-clock time.

### Fixed
- Configuring twice left two upload queues on one storage, each sending the same recording. There is one Client per
  process, and a closed Client's queue sends nothing.
- A golden test that passed kept none of what it measured. The measures (token edits and log-probability distances
  per head, the mean probability difference of the attribute heads) are kept with the promotion's record, also for
  a build that signs no tolerance and for a test that failed.
- `prefetch` reported no progress when the launch's own update check had already started the download. A listener
  that comes while a download runs gets its progress from where it stands.
- The Backend's name came from the folder as it was when the model was opened, so it could name the other CoreML
  build. The name comes from the build the promotion pipeline runs.
- One `diagnose()` report could say the config was fresh while the key was still unanswered, when the config
  arrived while the report was made. The config's state is read first.

## 2.0.2

The in-session failover no longer punishes a healthy Neural Engine (a developer measured two 2.0.1 rules firing on
normal recitation: blank output during held vowels and madd, and a deadline missed by the first chunk after the
Neural Engine sat idle).

- Blank output is a suspicion: when the Neural Engine writes nothing for a few chunks of audio with sound, the same
  audio is checked on the CPU engine in the background while the Neural Engine keeps serving. The CPU blank too:
  nothing happens (`promotions[].blank_confirmed_ok`). The CPU writing tokens: the take switches to the CPU from the
  first silent chunk, with nothing lost, and the incident carries the divergence.
- Behaviour change in the chunk stream: after a confirmed disagreement, `chunks()` and the chunks `append` returns
  hand out the chunks again from the first one in question, with the SAME `index` and `TajweedChunk.replaces ==
  true`, then continue in order (2.0.1 never handed an index out twice). On a chunk with `replaces`, replace what you
  have for that index and drop what you have for every later index (they come again in order); do not append.
  `heads()`, `decoded()` and `finish()` then give the CPU's replay of the whole take for takes up to 30 s, and the
  Neural Engine's chunks before the switch plus the CPU's after it for longer takes.
- A cold start is not a failure: a warm-up when a take starts and when the app becomes active; the first chunk of a
  take gets at least 1 s (max(1000 ms, 10 x p90)); later limits come from warm chunks only.
- A late chunk is served by the CPU and demotes nothing; late chunks in 3 sessions within 24 h, or one confirmed
  disagreement with the CPU, pause the build for 6 h (no new golden test). Off for good only for NaN or out-of-range
  output, a second confirmed disagreement, a golden or CPU mismatch, or a crash. An exception from the Neural Engine
  keeps the 2.0.1 rule (tested again a day later, at most three times).
- On the first launch of 2.0.2, builds that 2.0.1 set aside for silence or a late chunk are tested again and
  promoted again.
- Incident reports are kept on the device (7 days) even before `QuranLab.configure` is called, and sent once Quran
  Lab is configured and online. An app that never configures Quran Lab sends none.
- Staying on 2.0.1: `TajweedRecognizer(model: model, options: options, debugBuild: true, backend: .neuralEngine)`
  (it throws `invalidArgument` without `debugBuild: true`) uses the CoreML build already in the model folder and
  skips the promotion pipeline, the persisted record, every demotion and backoff, the deny-lists, the thermal and
  memory checks, and the promotions telemetry and incident reports; its deadline is the fixed 300 ms, so the slow
  first chunk after idle passes. Still applied: the per-take checks, including the blank rule, after which that
  recognizer stays on the CPU until you create a new one. You give up the golden test, the automatic fallback across
  sessions, the deny-lists, the background compile (the first load compiles inside `prepare()` or the first
  `startTake()`), and the Neural Engine telemetry and incident reports. Upgrading to 2.0.2 is the fix.

## 2.0.1

### CPU first, then the Neural Engine

- The first install downloads only the CPU files of the default context (2.0.0 downloaded the CoreML package,
  about 125 MB, before the first session), and the first session runs on the exact CPU engine.
- Neural Engine promotion is a persisted pipeline per model revision, context, CoreML build, OS build and
  device: download on an unmetered network (preferably a QLPD1 delta rebuilt on the device from the CPU
  weights, SHA-256 checked before CoreML sees it), compile at low priority (kept in Application Support,
  excluded from backup, redone after an OS update), warm-up, then a golden test of all five self-test clips
  through CoreML and the CPU engine in both directions (tokens, flagged sites, per-word verdicts; the planted
  mistake must be found), within the build's tolerance from the signed manifest. A passing build is always
  promoted; its speed is reported only. Retries after 1, 6 and 24 hours; never for a wrong result, NaN or crash.
- The swap happens only between sessions, to a warm model; a promoted device loads it again at the next launch
  and usually starts its first session on it, never waiting.
- In-session failover: an exception, NaN or out-of-range output, blank output over speech or a missed deadline
  switches the session to the CPU at that chunk, rebuilt from recent audio; the Neural Engine is set aside for
  that revision and OS. The CPU engine is closed while the Neural Engine serves (it would hold about 64 MB in
  its dot-product layout) and opened at the switch. The correction file of 2.0.0 is no longer used.
- `accel_deny` rules in the signed config keep the Neural Engine off on matching devices; every incident is
  reported (`promotion_failed`, `accelerator_failover`), and the telemetry gains a `promotions` entry.

### Recitation sharing

- The sharing sheet is offered where Quran Lab decides, per app, in the signed config; `Options.contributions`
  is ignored, and without a verified config nothing is offered. An app without `.quranLabSharing()` or a
  presenter now gets the SDK's sheet on iOS (2.0.0 counted the ask and showed nothing). Nothing is recorded or
  sent before the learner answers "Share".
- Asking: the sheet is shown at most three times per install, ever (the count carries over from 2.0.0);
  "Not now" may lead to a later ask within those three, a yes ends asking forever, and so does turning
  sharing off after a yes (the app's settings can still turn it on). A yes persists across copy decks, app
  wording and the upgrade from 2.0.0 (no sheet, no pause), and each session carries the version the learner
  agreed to. Stopping and deleting work whatever the learner agreed to.
- The consent sheet, default or yours: `Contributions.theme` themes the SDK's sheets; your own UI with
  `Contributions.setPresenter(_:)`, the SDK's localized strings and `Contributions.answer(share:)`; your own
  wording with `Contributions.setWording(_:)`, recorded as consent version `custom-<24 hex>` with its SHA-256
  sent with each session for Quran Lab to review.
- Copy deck 2026-11-09.1 (consent `share-2026-11-09`) in eight languages: no longer says the recited ayah is
  sent (it is not); new lines for a failed deletion and for the recovery code.
- Adaptive Opus bitrate on bad networks: 192, 96, 64 or 32 kbit/s, lowered when uploads fail or back up and
  raised again when they succeed, changed between segments of the same Ogg stream
  (`Contribution.segmentBitrates`).

### Telemetry and the platform client

- Deltas during the day (at launch, every 15 minutes in use, at background), each with a random `report_id`;
  new aggregate counters (launches, ayahs, ayahs per surah, words, tajweed rule checks and flags, sharing
  sheet outcomes, accelerator promotions). Register once per UTC day per install.
- In debug builds, one log line when Quran Lab's signed config names a newer SDK.
- Fixes: a segment upload that succeeds clears the session's backoff; a drain that ignores the backoff is
  honoured while another pass runs.
- `docs/platform-client.md`: what the SDK sends to Quran Lab, when, and what an app can change.

## 2.0.0 (first public release)

- TajweedFormer V4: `TajweedModel` loads a signed `sdk/v4.0` folder; `TajweedRecognizer` streams
  audio through the Neural Engine or the exact engine and keeps every head of the network;
  `score(surah:ayah:)` returns per-site tajweed verdicts with their evidence.
- Tajweed settings in three layers (app code, the portal's block, `calibration.json`), identical in
  every TajweedFormer SDK.
- Exact backend: the 35 conformance clips give the engine's expected outputs, every output of every
  chunk, through this SDK's own API. Neural Engine backend: token-identical to the reference on the
  35 conformance clips in every shipped context (greedy tokens of log_probs, checked on Apple silicon Macs).
- SwiftPM package, product and module `TajweedFormer`; iOS 15+, macOS 12+.
