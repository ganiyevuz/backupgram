package main

import (
	"errors"
	"fmt"
	"path/filepath"

	"github.com/gotd/td/tg"
)

// messageIDFromUpdates extracts the id of a just-sent message from the Updates
// returned by a send. It checks the common carriers: UpdateMessageID (maps the
// client random_id to the new id), and the new-message updates.
func messageIDFromUpdates(u tg.UpdatesClass) (int, bool) {
	var list []tg.UpdateClass
	switch v := u.(type) {
	case *tg.Updates:
		list = v.Updates
	case *tg.UpdatesCombined:
		list = v.Updates
	default:
		return 0, false
	}
	for _, upd := range list {
		switch m := upd.(type) {
		case *tg.UpdateMessageID:
			return m.ID, true
		case *tg.UpdateNewChannelMessage:
			if msg, ok := m.Message.(*tg.Message); ok {
				return msg.ID, true
			}
		case *tg.UpdateNewMessage:
			if msg, ok := m.Message.(*tg.Message); ok {
				return msg.ID, true
			}
		}
	}
	return 0, false
}

// messageByID finds the message with the given id in a getMessages response.
func messageByID(msgs tg.MessagesMessagesClass, id int) (*tg.Message, error) {
	var list []tg.MessageClass
	switch v := msgs.(type) {
	case *tg.MessagesMessages:
		list = v.Messages
	case *tg.MessagesMessagesSlice:
		list = v.Messages
	case *tg.MessagesChannelMessages:
		list = v.Messages
	default:
		return nil, fmt.Errorf("unexpected messages response %T", msgs)
	}
	for _, mc := range list {
		if msg, ok := mc.(*tg.Message); ok && msg.ID == id {
			return msg, nil
		}
	}
	return nil, fmt.Errorf("message %d not found", id)
}

// errOtherSender reports a message this bot did not send.
var errOtherSender = errors.New("this bot did not send it, so it may not be your backup")

// checkSender refuses a message that the bot did not send: any member of the chat can
// post a file, and a restore runs the SQL inside it. A channel post names no author, so
// it is accepted with a warning: only the channel's admins can post one.
func checkSender(msg *tg.Message, botID int64) (warning string, err error) {
	if msg.Out {
		return "", nil
	}
	if from, ok := msg.FromID.(*tg.PeerUser); ok && from.UserID == botID {
		return "", nil
	}
	if msg.Post {
		return "a channel post does not say whether this bot sent it: any admin of the channel could have", nil
	}
	return "", errOtherSender
}

// documentFromMessages finds the message with the given id in a getMessages
// response and returns its document plus the document's filename. It errors if
// the message is absent or carries no document.
func documentFromMessages(msgs tg.MessagesMessagesClass, id int) (*tg.Document, string, error) {
	msg, err := messageByID(msgs, id)
	if err != nil {
		return nil, "", err
	}
	media, ok := msg.Media.(*tg.MessageMediaDocument)
	if !ok {
		return nil, "", fmt.Errorf("message %d has no document", id)
	}
	doc, ok := media.Document.(*tg.Document)
	if !ok {
		return nil, "", fmt.Errorf("message %d document is unavailable", id)
	}
	fallback := fmt.Sprintf("restore-%d", id)
	name := fallback
	for _, attr := range doc.Attributes {
		if fn, ok := attr.(*tg.DocumentAttributeFilename); ok && fn.FileName != "" {
			name = fn.FileName
			break
		}
	}
	// The filename is supplied by the Telegram server (untrusted). Strip any
	// directory components so it can never escape the caller's output dir
	// (path traversal via "../" or an absolute path).
	name = filepath.Base(name)
	if name == "." || name == ".." || name == "/" {
		name = fallback
	}
	return doc, name, nil
}
