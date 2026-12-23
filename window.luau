tern.command({
	id = "open",
	title = "Open Flashcards",
	description = "Open the Flashcards pane.",
	icon = "box",
	run = function(cx)
		local pane = cx:new_block("tern-anki.cards", nil, "beside")
		if not pane then
			cx:toast("error", "Flashcards", "Flashcards is not available on this host.")
		end
	end,
})
