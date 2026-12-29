title: Local RAG on a Mac: ask your own files, offline
h1: Local RAG on a Mac
description: Two ways to have a local model answer from the files on your Mac: import documents into a chat app, or let the model search your folders over MCP. With a setup in LM Studio.
short: Import documents into a chat, or let a local model search your folders.
date: 2026-12-28

RAG has two halves. One finds the passages that matter, the other writes an answer from them. On a Mac both can run without a server. The choice is where the finding happens: inside the chat app, over documents you import, or in an index of your folders that the model searches.

## What finds the passages

| | You give it | It reads | It finds with |
| --- | --- | --- | --- |
| [LM Studio](https://lmstudio.ai/docs/app/basics/rag) | Files attached to a chat | Word, PDF and plain text | The whole file if it fits, retrieval if it is long |
| [AnythingLLM](https://docs.anythingllm.com/chatting-with-documents/introduction) | Documents uploaded to a workspace | Documents | all-MiniLM-L6-v2, trained mostly on English, and LanceDB; you can change both |
| [Omni](https://hanxiao.io/omni/) with a chat app | Folders, kept up to date | Documents, code, scans, photos, audio, video | jina-embeddings-v5.1-omni, and no vector database |

From each project’s documentation on December 28, 2026.

For a few documents and a few questions, attach them and be done. An index pays off when you do not know which file has the answer, when the files keep changing, or when some of them are scans, photos or recordings.

## Omni with a local model in LM Studio {steps}

1. Install Omni with `brew install omni`, open it once and add the folders the model may search.
2. In LM Studio 0.3.17 or later, download a model that can call tools.
3. In the right sidebar open Program, then Install > Edit mcp.json, and add the server below.
4. Ask a question whose answer is in your files.

```
{
  "mcpServers": {
    "omni": {
      "command": "/Applications/Omni.app/Contents/Helpers/omni",
      "args": ["mcp"]
    }
  }
}
```

The model runs in LM Studio, the search runs in Omni, and `omni mcp` connects them over a private socket. Once both have downloaded their models, no network is needed. Other chat apps work the same way if they can start an MCP server from a command.

LM Studio warns that MCP servers can use many tokens, so give the model a long context.

## Do you need a vector database?

Not for the files of one Mac. Omni compares each question with every passage, using one bit for each number of a vector, and ranks the best ones again at full precision. Over 946,568 passages that takes 6 to 16 milliseconds, [depending on the Mac](https://hanxiao.io/omni/benchmarks/). [The film](https://hanxiao.io/omni/films/no-vector-database/) shows how.

## Your own pipeline

Turn on Settings > Serving, and Omni answers on `127.0.0.1:51234`: `/v1/search` returns passages with their file and page, and `/v1/embeddings` takes the OpenAI request format.

```
curl 127.0.0.1:51234/v1/search -d '{"query": "termination clause", "top_k": 5}'
```

## What to expect

- The answer is as good as the model that writes it. Try questions you know the answer to first.
- Ask for the file and the page, then open it. Omni returns both with each passage.
- With a cloud model the search is still local, but the passages it reads leave the Mac. [How that works with Claude, Codex and Cursor](https://hanxiao.io/omni/guides/search-mac-files-from-claude-codex-cursor/).
