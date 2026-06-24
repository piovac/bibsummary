-- BibSummary — summarize the linked PDF(s) of the selected BibDesk publication(s)
-- and attach each summary back as a linked Markdown file.
--
-- All configuration (provider, model, API keys, prompt) lives in the companion
-- shell script's config file — NOT in here. See README.md.
--
-- Install: run ./install.sh, which compiles this to BibSummary.scpt in
--   ~/Library/Application Support/BibDesk/Scripts/
-- and places the helper in
--   ~/Library/Application Support/BibSummary/bibsummary.sh

property scriptTitle : "BibSummary"
property scriptVersion : "0.2.0" -- see CHANGELOG.md
property autoFileAfterLinking : true -- let BibDesk move/rename the .md per your auto-file format
property debugDialogs : true -- true = modal dialogs you can read; set false for quiet notifications
property promptForProfile : true -- true = ask "Run / Config…" at start; Config… picks a config profile
property configDir : ".config/bibsummary/" -- where config.conf and any alternate *.conf profiles live (relative to home)

on run
	tell application "BibDesk"
		if (count of documents) is 0 then
			my notify("No bibliography document is open.")
			return
		end if
		set pubList to selection of front document
	end tell
	
	if pubList is {} then
		my notify("Select at least one publication first.")
		return
	end if

	-- Pick which config to use (Run = default; Config… = an alternate *.conf profile).
	set confOverride to ""
	if promptForProfile then
		try
			set confOverride to my chooseConfig()
		on error number -128
			return -- user cancelled
		end try
	end if

	set total to count of pubList
	set okCount to 0
	set truncWarnings to {}
	repeat with thePub in pubList
		try
			set theWarn to my summarizePub(thePub, confOverride)
			set okCount to okCount + 1
			if theWarn is not "" then set end of truncWarnings to theWarn
		on error errMsg
			my notify("Error: " & errMsg)
		end try
	end repeat
	set finishMsg to "Finished " & okCount & " of " & total & " summaries."
	if (count of truncWarnings) > 0 then
		set AppleScript's text item delimiters to return
		set warnText to truncWarnings as text
		set AppleScript's text item delimiters to ""
		set finishMsg to finishMsg & return & return & "Note: only part of the PDF was summarized (raise MAX_CHARS):" & return & warnText
	end if
	my notify(finishMsg)
end run

-- Ask whether to run with the default config or an alternate profile.
-- Returns "" for the default, or a POSIX path to the chosen .conf file.
-- Raises -128 (user cancel) to abort the whole run.
on chooseConfig()
	set dlg to display dialog (scriptTitle & ": summarize the selected publication(s)?") ¬
		buttons {"Cancel", "Config…", "Run"} default button "Run" with title scriptTitle
	if button returned of dlg is "Run" then return ""

	-- Config…: list *.conf profiles in the config directory.
	set confDirPosix to (POSIX path of (path to home folder)) & configDir
	set listing to do shell script "cd " & quoted form of confDirPosix & " 2>/dev/null && ls -1 *.conf 2>/dev/null || true"
	if listing is "" then
		display dialog (scriptTitle & ": no .conf profiles found in " & confDirPosix) buttons {"OK"} default button "OK" with title scriptTitle
		error number -128
	end if
	set profileList to paragraphs of listing
	set chosen to choose from list profileList with prompt "Choose a config profile:" default items (item 1 of profileList)
	if chosen is false then error number -128 -- cancelled the list
	return confDirPosix & (item 1 of chosen)
end chooseConfig

on summarizePub(thePub, confOverride)
	tell application "BibDesk"
		set theDoc to front document
		set theKey to cite key of thePub
		-- Capture a stable handle so we can re-find the pub after the shell call.
		set thePubId to missing value
		try
			set thePubId to id of thePub
		end try
		set theTitle to ""
		try
			set theTitle to value of field "Title" of thePub
		end try
		set theFiles to linked files of thePub
	end tell
	
	if theFiles is {} then error "No linked file on " & theKey
	
	-- Prefer the first linked PDF; fall back to the first linked file.
	set pdfPath to ""
	repeat with f in theFiles
		set p to POSIX path of f
		if (p ends with ".pdf") or (p ends with ".PDF") then
			set pdfPath to p
			exit repeat
		end if
	end repeat
	if pdfPath is "" then set pdfPath to POSIX path of (item 1 of theFiles)
	
	-- Run the helper. It lives in a sibling support folder (NOT the Scripts
	-- folder, so it doesn't show up as its own entry in BibDesk's Scripts menu).
	set supportDir to (POSIX path of (path to application support folder from user domain)) & "BibSummary/"
	set helper to supportDir & "bibsummary.sh"
		-- An alternate profile is passed via the BIBSUMMARY_CONF env var the helper reads.
		set envPrefix to "BIBSUMMARY_EMIT_STATS=1 "
		if confOverride is not "" then set envPrefix to envPrefix & "BIBSUMMARY_CONF=" & quoted form of confOverride & " "
	set cmd to envPrefix & quoted form of helper & " " & ¬
		quoted form of pdfPath & " " & ¬
		quoted form of theKey & " " & ¬
		quoted form of theTitle
	-- The helper prints the .md path, plus an optional "STATS …" line we parse.
		set rawOut to do shell script cmd -- throws with stderr on failure
		set mdPath to ""
		set statLine to ""
		repeat with ln in (paragraphs of rawOut)
			set ln to ln as text
			if ln starts with "STATS " then
				set statLine to ln
			else if ln is not "" then
				set mdPath to ln
			end if
		end repeat
	
	-- Re-resolve the publication by id (the loop reference can go stale across
	-- the shell call), link the summary, then optionally auto-file it.
	-- BibDesk stores linked files as macOS aliases, so add an alias (with fallbacks).
	tell application "BibDesk"
		if thePubId is not missing value then
			set theTarget to publication id thePubId of theDoc
		else
			set theTarget to thePub
		end if

		set linkedOK to false
		try
			add (POSIX file mdPath as alias) to beginning of linked files of theTarget
			set linkedOK to true
		end try
		if not linkedOK then
			try
				add (POSIX file mdPath) to beginning of linked files of theTarget
				set linkedOK to true
			end try
		end if
		if not linkedOK then
			-- last resort: append to the property directly
			set linked files of theTarget to ((linked files of theTarget) & {(POSIX file mdPath as alias)})
		end if

		if autoFileAfterLinking then
			try
				tell theTarget to auto file
			end try
		end if
	end tell
	-- Tell the caller if the model only saw part of the paper.
	if statLine is not "" then
		set ct to my parseStat(statLine, "chars_total")
		set cs to my parseStat(statLine, "chars_sent")
		if (ct is not missing value) and (cs is not missing value) and (ct > cs) then
			return theKey & ": sent " & cs & " of " & ct & " characters"
		end if
	end if
	return ""
end summarizePub

-- Pull an integer value out of a "STATS key=NN key2=MM" line; missing value if absent.
on parseStat(statLine, statKey)
	set marker to statKey & "="
	set AppleScript's text item delimiters to marker
	set parts to text items of statLine
	set AppleScript's text item delimiters to ""
	if (count of parts) < 2 then return missing value
	set afterMarker to item 2 of parts
	set AppleScript's text item delimiters to " "
	set firstTok to text item 1 of afterMarker
	set AppleScript's text item delimiters to ""
	try
		return firstTok as integer
	on error
		return missing value
	end try
end parseStat

on notify(theMsg)
	if debugDialogs then
		display dialog (scriptTitle & ": " & theMsg) buttons {"OK"} default button "OK"
	else
		display notification theMsg with title scriptTitle
	end if
end notify
