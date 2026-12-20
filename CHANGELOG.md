# Changelog

### 2.7.0 listings print as boxed tables with a footer line and the next command; up all and images --pull show one row per service or image; a mistyped action suggests the nearest name; nextport prints only the number when piped
### 2.6.0 envs extract moves plain environment values from a service compose file into its .env, after showing the changes; dc docs TOPIC also works when DOCS.md has CRLF line endings
### 2.5.1 import offers random secrets, next free ports, and typed values for compose variables that have no value, and writes them to the service .env

### 2.5.0 import turns a pasted docker run command or compose file into a new service, with next free ports and keys in the service .env
### 2.4.0 schedule logs stamp each run and mark each new day; dc schedule logs ACTION shows runs by day
### 2.3.0 enable and disable take an app name to turn one app in a service on or off
### 2.2.4 schedule list hides log paths; dc schedule logs shows them
### 2.2.3 host list shows a spinner while probing each host
### 2.2.2 archive refuses services that are up; enabled-but-down asks to disable first
### 2.2.1 schedule logs go in .logs; dc schedule offers to move old jobs and logs
### 2.2.0 clean replaces prune, also removes unused named volumes, and clean --yes can be scheduled
### 2.1.0 up can be scheduled to start every enabled service
### 2.0.1 .env inline comments work again; pull, hosts, and bashrc still run; env keys stay out of script state
### 2.0.0 update, tidy --undo, images --pull, host, and setup replace older actions
### 1.11.5 table-driven dispatch, shared helpers, and pipefail
### 1.11.4 faster startup, tables, env scans, and version check
### 1.11.3 safer env load, unused, disable, create, prune, and exit codes
### 1.11.2 unused scans compose refs in one pass
### 1.11.1 unused shows a spinner while scanning
### 1.11.0 unused asks before removing unused keys
### 1.10.0 unused lists env keys no service references
### 1.9.0 cmd prints docker compose up with env files
### 1.8.0 versioning is major.feature.fix; rename asks before env keys
### 1.7.66 add appends another app to a service compose file
### 1.7.65 rename renames a service folder and safe env keys
### 1.7.64 up can enable a disabled service after confirm
### 1.7.63 envs fill seeds missing service env keys
### 1.7.62 backups go in a .backup folder
### 1.7.61 move checks pack permissions before confirm
### 1.7.60 move reads project and service env files
### 1.7.59 move completes remembered host names
### 1.7.58 move keeps archived services archived
### 1.7.57 list paints archived status correctly
### 1.7.56 archive and unarchive disabled services
### 1.7.55 where keeps the env var name case
### 1.7.54 where shows which services use an env var
### 1.7.53 envs sorts by source then name
### 1.7.52 envs table shows shared or service source
### 1.7.51 envs values expands nested env references
### 1.7.50 envs lists compose vars for a service
### 1.7.49 version only offers update when remote is newer
### 1.7.48 list env dash no longer breaks printf
### 1.7.47 list shows whether each service has an env file
### 1.7.46 ports and nextport read every service env file
### 1.7.45 schedule add works when add was taken as a service
### 1.7.44 version asks to update again on a normal terminal
### 1.7.43 env edits the project file or a service .env
### 1.7.42 compose loads env files from the service folder
### 1.7.41 README points to DOCS.md and CHANGELOG.md
### 1.7.40 docs shows the command reference
### 1.7.39 scheduled pull runs without asking questions
### 1.7.38 schedule installs cron jobs for actions like pull
### 1.7.37 pull lists image updates with the same marks
### 1.7.36 restore puts back the env file from tidy
### 1.7.35 tidy keeps env categories together and sorts ports
### 1.7.34 nextport starts at STARTING_PORT or 5000
### 1.7.33 nextport shows the next free host port
### 1.7.32 tidy organizes the env file and sorts ports
### 1.7.31 hosts lists the short names ready for move
### 1.7.30 key remembers a short host name for move
### 1.7.29 bashrc adds its source line when you say yes
### 1.7.28 receive keeps the move stream away from docker
### 1.7.27 move accepts the other host's script folder
### 1.7.26 key uses the host you typed, and move says when it is contacting that host
### 1.7.25 key installs the SSH key on a host when you say yes
### 1.7.24 key creates an SSH key and prints how to install it
### 1.7.23 move shows a progress bar while copying
### 1.7.22 move sends a service to another host
### 1.7.21 cp copies files and prune removes unused Docker data
### 1.7.20 help groups actions and adds stats, top, exec, and df
### 1.7.19 enabled services list above disabled ones
### 1.7.18 edit opens the editor on the terminal
### 1.7.17 issue lists containers that need attention
### 1.7.16 ps keeps blank ports from moving the service name
### 1.7.15 update downloads once and repull does not loop
### 1.7.14 ps lists every container from docker ps
### 1.7.13 Clearer banner, image rows, and ps table
### 1.7.12 One action list drives help and completion
### 1.7.11 Pull lists images that have updates
### 1.7.10 Lists group rows and line up columns
### 1.7.9 Status marks on list, images, pull, and prompts
### 1.7.8 Pull reads RepoDigests when the list digest is blank
### 1.7.7 Batch actions print one line per service
### 1.7.6 Pull matches the index or platform digest
### 1.7.5 Pull skips images already at the registry digest
### 1.7.4 Added repull to re-download repo files
### 1.7.3 Non-git update refreshes every repo file
### 1.7.2 Quoted stub placeholders and bridge network_mode
### 1.7.1 Added bashrc action to print the dc.bash source line
### 1.7.0 One command runner, logs/ps/config, and update checks only on version and update
### 1.6.0 Added images and pull actions, and a sourced dc.bash helper
### 1.5.0 Updated edit function to check disabled services
### 1.4.5 Added Env action and fixed edit action
### 1.4.0 Fixed list action and added edit action
### 1.3.0 Better help menu, Ports action
### 1.2.1 Added gitignore file
### 1.2.0 Better CLI responses
### 1.1.1 Fixed listing of running containers
### 1.1.0 Added new list visual, run version check on start of script
### 1.0.1 Add note about being up-to-date on version check
### 1.0.0 First release
