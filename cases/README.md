# Cases

What Gitea answers, and what has to come out of it. The app and the notifier have to decide alike when a pull request is ready, so both have to pass every case here. `notifying/` and `reading/frugal.json` are for the notifier alone: only it decides when to notify, and only it remembers something from one look to the next. `reading/asked-for.json` is for the app alone: someone opens a notification and wants to see exactly this pull request.

**A new rule needs a case, and it has to be in both languages.** The rules are in `notifier/src/rules/` and, in Swift, in the app. The CI does not notice a missing one: the random comparison finds a rule that only one side has, but not what both do wrong, and it does not look at the loading. How the guard works is in the [README](../README.md#the-rules).

Every file has `about`, `common` and `cases`. What is in `common` counts for each case that does not have the same field itself, and `null` takes it back. A field that is not described here is an error.

## `rules/`: one pull request

| Field | Meaning |
|---|---|
| `name` | what the case shows, only once in each file |
| `pull`, `change` | the pull request as Gitea sends it, and what is different in this case |
| `checks`, `files`, `reviews` | lists as Gitea sends them. No `files`: not loaded |
| `rules` | all protection rules of the repository, in Gitea's order |
| `branch` | what Gitea says about the target branch. Without `rules` it is all that is known, together with them it only says who may merge |
| `automatic` | labels that mean "merged automatically" |
| `expect` | see below |
| `now`, `stillChecking`, `app` | only for the app: the time, whether the conflict is new, and in which group the pull request is listed |

`expect` holds only what differs from the usual:

| Field | Usual | Meaning |
|---|---|---|
| `step` | `merge` | the button in the app: `merge`, `protected` (by overriding) or `none` |
| `ready` | like `step` | whether there is a notification that it is ready. `false` if there is a button, but a check that is not required is red or still running |
| `red` | `false` | whether a check failed |
| `automatic` | `false` | whether it is merged automatically |
| `unknown` | `[]` | `rules` or `files`, if the user may not read them |
| `title` | not compared | the title in a notification |
| `checks` | not compared | what a notification says about the checks: `none`, `green`, `skipped`, `ci failed`, `2 failed` or `not mentioned` |

`"expect": {"unreadable": true}` means that one of the answers is not what it should be. Then the pull request cannot be shown at all.

## `notifying/`: when there is a notification

| Field | Meaning |
|---|---|
| `pull`, `rules` | what counts for every pull request, as above. Without `rules` there are none |
| `bodies` | pull requests to refer to: `"@green"`, or `{"@": "green", "change": {"number": 2}}` for one with changes |
| `settings` | what someone has chosen in the app, in the form it has in the relay. Without a choice only "ready" is on |
| `looks` | one after the other, a minute apart. The first one is at 12:01 UTC on 2026-12-23. In between, the state gets stored and read again |

Fields of a look, all but `expect` can be missing:

| Field | Meaning |
|---|---|
| `after` | seconds since the look before, if it is not 60 |
| `pulls` | what is open: `repo` (usually `a/b`), and `change`, `checks`, `files`, `reviews`, `rules`, `branch` as above |
| `settings`, `off` | other settings from now on, and notifications turned off |
| `notLoaded`, `leftOut`, `onRequest`, `closed`, `completeRepos`, `mergeableRepos` | as in `reading/`. Usually `a/b` is complete, and what is complete is mergeable |
| `answer` | what the relay says about the notifications of this look: `accepted` (usual), `dropped` or `none` |
| `earlier` | the same for those that got no answer before. It arrives after this look |
| `expect` | `due`: the notifications, like `ready a/b#1`, or `new and ready a/b#1` if one says both. `lookAgain`: in how many seconds, if not at the usual time. `remembered`: which pull requests it still knows, not compared if missing |

## `reading/`: everything that is open

| Field | Meaning |
|---|---|
| `bodies` | parts for the answers. `"@pull"` stands for one of them, `{"@": "pull", "number": 2}` for one with changes |
| `usual` | answers that are there if someone asks and the look has no other answer for it |
| `account`, `levels` | the user's id (7) and the chosen level of a repository |
| `including` | only for the app: pull requests someone wants to see in any case |
| `frugal` | only for the notifier: it remembers from one look to the next what cannot have changed |
| `looks` | one after the other, each with `answers` and `expect` |

An answer is given once and has to be asked for, otherwise the case fails. So does a request without an answer.

| Field | Meaning |
|---|---|
| `get` | below `/api/v1/repos/`, with the query sorted by name and without `limit=50` and `page=1` |
| `body` or `text` | JSON, or anything else |
| `status`, `total`, `date` | 200, the number of entries (`null`: not mentioned), and the time in the header, if they are different |
| `failure` | there is no answer at all |
| `always` | for every request that begins like this, as often as someone asks |

`expect` is either `error` or what comes out: `pulls` by id, each like `expect` above, and the lists `notLoaded`, `leftOut`, `onRequest`, `closed`, `readOnlyRepos` (only for the app; all of these are empty if they are missing), `completeRepos` and `mergeableRepos`.
