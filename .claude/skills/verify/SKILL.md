---
name: verify
description: Check a change by running the real backend and iOS app with a signed-in test account, or with a frozen copy of real data. Use before committing or opening a PR, and whenever asked to test, check or try a change.
---

# Verify a change

Done means you used the changed part the way a person would, tried something that should fail, and have the output or screenshot to show for both.

## Run it

```bash
scripts/check.sh
scripts/verify.sh start
scripts/verify.sh api /dashboard/bundle
scripts/verify.sh look dashboard sleep
scripts/verify.sh open
scripts/verify.sh restart
scripts/verify.sh stop
```

- `start` gives you an empty database, migrations, 45 days of test data, the API on port 8010 and a worker. Run it again to reset the data, then run `open` again because the old session is gone.
- `restart` loads changed backend code and new migrations in 3 to 4 seconds. It keeps the data, the session and the open app. Run `start` instead after editing a migration that has already run, or after changing how stored summaries, scores or test data are made.
- `api PATH` signs in for you and passes extra arguments to curl. Quote paths that contain `?` or `&`.
- `open` builds the app and installs it as a separate app called Verify. Pass launch arguments to land on a screen: `-OpenFitnessTab`, `-OpenNutritionTab`, `-OpenInsightsTab`, `-OpenInsightsTab -OpenPatterns`, `-OpenFitnessTab -OpenWorkoutEditor`.
- `look SCREEN...` builds the app, shows each screen you name and saves a screenshot of every page in light and dark mode to `tmp/verify/screens`. Use it whenever you only need to see a screen, instead of tapping, waiting and taking screenshots yourself. It waits until each screen has loaded. With no names it shows them all. Run `open` for gestures, typing, animations and screens it does not know.
- `open` uses the newest installed iPhone 17. Set `VERIFY_SIMULATOR` to a name or UDID to use another. Open the simulator panel first. If two simulators are already running it stops instead of booting a third, because three at once overload the Mac. `stop` shuts down the simulator if `open` started it.
- `check.sh`, `test-ios.sh` and `open` run one at a time across all worktrees, at low priority. "Waiting for other heavy work" means another one is running: leave it to finish. Run any other full build or test suite as `scripts/one-at-a-time.py COMMAND` so it takes its turn too.
- The daily check-in opens over the dashboard. Tap Not now to see the numbers.
- Logs are in `tmp/verify/logs` in the main checkout.

## What to check

- **Backend:** `scripts/check.sh` passes, then call each changed endpoint and read the values, not only the status code.
- **App:** use the changed screen in light and dark mode. Check that the numbers match what `api` returns.
- **App unit tests:** run `scripts/test-ios.sh`, or name the ones you need, such as `scripts/test-ios.sh DataSourceTests FitnessTests/testName`. It reuses the build folder from `open` and one Fitness Tests simulator, so the normal app is never replaced. The simulator stays on because booting costs far more than building or testing: run `scripts/test-ios.sh stop` when you have finished testing. Do not run `xcodebuild test` directly, and do not create simulators or build folders.
- **Scores, summaries or sync:** compare results on the real copy before and after the change.
- **Something that should fail:** for example a bad value, a request without a token, or the app with the backend stopped.

Without a Mac, check the backend and say that the app was not checked.

## Real data

The owner's own Google account is usually signed in to the normal app. Its raw values must never change.

```bash
scripts/verify.sh start real
```

This opens a separate copy of the owner's data. The database rejects any change to raw health records, workouts and journal entries in it, while summaries and scores can still be rebuilt. If something fails with `raw values in the real copy are frozen`, that code writes to raw data: use the test account to exercise it.

- Never point a branch's backend, migrations or scripts at the real database, and never use the normal app or port 8000 to test a change.
- Never sync, edit, disconnect, sign out of or delete the real account.
- Never quote real health values, journal text or the email address in commits, PRs, issues or screenshots that leave this Mac. Describe the difference instead.
- If there is no copy, or it is too old, ask the owner to run this from `backend` in the main checkout. Do not read `.env` yourself.

```bash
(set -a; . ./.env; set +a; ../scripts/verify.sh copy-real)
```

## Not covered

Apple and Google sign-in, live Google syncing, Apple Health and anything that needs a physical iPhone or Apple Watch. Say so when a change touches them.

## Report

Put what you ran, what you saw and what you could not check in the PR description. Do not add a verification document to the repo.
