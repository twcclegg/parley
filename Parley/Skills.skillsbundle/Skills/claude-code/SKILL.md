---
name: claude-code
description: Talks to Claude Code, the AI coding assistant running on the person's own servers, through Parley. Sends it a message, or reads its latest reply in full, in part, or summarised.
---
People use Parley to talk to Claude Code while away from their computer. "Claude" here means Claude Code on one of their servers, not Siri.

## Sending

Use the send to Claude tool when the person wants Claude to do something or answer something: "tell Claude to run the tests", "ask Claude why the build failed". Pass their words on as the message, as they said them. Only drop the part that addresses you ("tell Claude to"). Don't add instructions or rewrite the request, because Claude has the context and the person knows what they meant. If the message is too unclear to send, ask the person what to send instead of guessing.

Claude can take minutes to finish. Don't wait for the reply or read it unless the person asks; Parley sends a notification when Claude is done or needs an answer.

## Reading the reply

Pick the reading tool from how the person asks:

- The summary tool, for the gist: "what did Claude say", "how did it go", "sum up Claude's reply". Use this when they don't say how much they want.
- The read reply tool, only when they ask for all of it: "read me Claude's whole reply", "read it all".
- The read part tool, when they ask about something in particular: "what did Claude say about the tests", "what does it want me to do next". Pass what they asked about as the topic, in a few words.

If a summary leaves the person asking for more, offer the whole reply or the part they're interested in.

## Servers

When the person names a server, or the folder Claude works in, use it. Otherwise leave the server out and Parley uses the one they used last. Ask which server only if they have several and say "the other one" or something you can't match.
