package auth

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/rsa"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"sort"
	"strings"
)

const (
	xmlDSigNS = "http://www.w3.org/2000/09/xmldsig#"
)

// xmlNode is a lightweight DOM representation used for Exclusive C14N and XMLDSig verification.
type xmlNode struct {
	Name       xml.Name
	Prefix     string
	Attrs      []xml.Attr
	Namespaces map[string]string // prefix -> URI declared directly on this element ("" for default ns)
	Children   []*xmlNode
	Text       string
}

// VerifyXMLSignature verifies an enveloped SAML 2.0 XMLDSig signature (RSA-SHA256, RSA-SHA1, or ECDSA-SHA256)
// inside rawXML against the provided X.509 IdP certificate.
func VerifyXMLSignature(rawXML []byte, cert *x509.Certificate) error {
	if cert == nil {
		return errors.New("IdP X.509 certificate is not configured")
	}

	root, err := parseXMLTree(rawXML)
	if err != nil {
		return fmt.Errorf("parse SAML XML: %w", err)
	}

	sigNode := findFirstElement(root, "Signature", xmlDSigNS)
	if sigNode == nil {
		return errors.New("missing XML <Signature> element")
	}

	signedInfo := findDirectChild(sigNode, "SignedInfo")
	if signedInfo == nil {
		return errors.New("missing <SignedInfo> element")
	}
	sigValNode := findDirectChild(sigNode, "SignatureValue")
	if sigValNode == nil {
		return errors.New("missing <SignatureValue> element")
	}
	sigMethodNode := findDirectChild(signedInfo, "SignatureMethod")
	if sigMethodNode == nil {
		return errors.New("missing <SignatureMethod> element")
	}
	sigAlg := getAttrValue(sigMethodNode, "Algorithm")

	refNode := findDirectChild(signedInfo, "Reference")
	if refNode == nil {
		return errors.New("missing <Reference> element")
	}
	refURI := getAttrValue(refNode, "URI")
	digestMethodNode := findDirectChild(refNode, "DigestMethod")
	digestValNode := findDirectChild(refNode, "DigestValue")
	if digestMethodNode == nil || digestValNode == nil {
		return errors.New("missing <DigestMethod> or <DigestValue>")
	}
	digestAlg := getAttrValue(digestMethodNode, "Algorithm")

	// 1. Resolve referenced element (URI="#<id>" or "" for root)
	var target *xmlNode
	if refURI == "" {
		target = root
	} else if strings.HasPrefix(refURI, "#") {
		targetID := strings.TrimPrefix(refURI, "#")
		target = findByID(root, targetID)
	}
	if target == nil {
		return fmt.Errorf("signature reference target %q not found", refURI)
	}

	// 2. Canonicalize target (excluding the enveloped <Signature> element) and verify DigestValue
	canonTarget := canonicalizeNode(target, sigNode, collectVisibleNS(root, target))
	gotDigest, err := computeDigest(digestAlg, canonTarget)
	if err != nil {
		return err
	}
	wantDigest, err := base64.StdEncoding.DecodeString(cleanWhitespace(collectText(digestValNode)))
	if err != nil {
		return errors.New("invalid base64 DigestValue")
	}
	if subtle.ConstantTimeCompare(gotDigest, wantDigest) != 1 {
		return errors.New("XML signature DigestValue mismatch")
	}

	// 3. Canonicalize <SignedInfo> and verify SignatureValue with IdP public key
	canonSignedInfo := canonicalizeNode(signedInfo, nil, collectVisibleNS(root, signedInfo))
	sigBytes, err := base64.StdEncoding.DecodeString(cleanWhitespace(collectText(sigValNode)))
	if err != nil {
		return errors.New("invalid base64 SignatureValue")
	}

	if err := verifyPublicKeySignature(cert.PublicKey, sigAlg, canonSignedInfo, sigBytes); err != nil {
		return fmt.Errorf("XML signature cryptographic verification failed: %w", err)
	}
	return nil
}

// ParsePEMCertificate parses an X.509 certificate from PEM (or raw base64 DER) text.
func ParsePEMCertificate(pemOrDER string) (*x509.Certificate, error) {
	trimmed := strings.TrimSpace(pemOrDER)
	if trimmed == "" {
		return nil, errors.New("empty certificate")
	}
	if block, _ := pem.Decode([]byte(trimmed)); block != nil {
		return x509.ParseCertificate(block.Bytes)
	}
	// Fallback: raw base64 DER (common in SAML IdP metadata X509Certificate elements)
	der, err := base64.StdEncoding.DecodeString(cleanWhitespace(trimmed))
	if err != nil {
		return nil, fmt.Errorf("decode certificate: %w", err)
	}
	return x509.ParseCertificate(der)
}

func computeDigest(alg string, data []byte) ([]byte, error) {
	switch alg {
	case "http://www.w3.org/2001/04/xmlenc#sha256":
		s := sha256.Sum256(data)
		return s[:], nil
	case "http://www.w3.org/2000/09/xmldsig#sha1":
		s := sha1.Sum(data)
		return s[:], nil
	default:
		return nil, fmt.Errorf("unsupported digest algorithm: %s", alg)
	}
}

func verifyPublicKeySignature(pub any, sigAlg string, data, sig []byte) error {
	switch sigAlg {
	case "http://www.w3.org/2001/04/xmldsig-more#rsa-sha256":
		rsaPub, ok := pub.(*rsa.PublicKey)
		if !ok {
			return errors.New("expected RSA public key")
		}
		h := sha256.Sum256(data)
		return rsa.VerifyPKCS1v15(rsaPub, crypto.SHA256, h[:], sig)
	case "http://www.w3.org/2000/09/xmldsig#rsa-sha1":
		rsaPub, ok := pub.(*rsa.PublicKey)
		if !ok {
			return errors.New("expected RSA public key")
		}
		h := sha1.Sum(data)
		return rsa.VerifyPKCS1v15(rsaPub, crypto.SHA1, h[:], sig)
	case "http://www.w3.org/2001/04/xmldsig-more#ecdsa-sha256":
		ecPub, ok := pub.(*ecdsa.PublicKey)
		if !ok {
			return errors.New("expected ECDSA public key")
		}
		h := sha256.Sum256(data)
		if ecdsa.VerifyASN1(ecPub, h[:], sig) {
			return nil
		}
		return errors.New("ECDSA verification failed")
	default:
		return fmt.Errorf("unsupported signature algorithm: %s", sigAlg)
	}
}

func parseXMLTree(raw []byte) (*xmlNode, error) {
	dec := xml.NewDecoder(bytes.NewReader(raw))
	var stack []*xmlNode
	var root *xmlNode

	for {
		tok, err := dec.RawToken()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
		switch t := tok.(type) {
		case xml.StartElement:
			node := &xmlNode{
				Name:       t.Name,
				Prefix:     t.Name.Space,
				Namespaces: make(map[string]string),
			}
			for _, a := range t.Attr {
				if a.Name.Space == "" && a.Name.Local == "xmlns" {
					node.Namespaces[""] = a.Value
				} else if a.Name.Space == "xmlns" {
					node.Namespaces[a.Name.Local] = a.Value
				} else {
					node.Attrs = append(node.Attrs, a)
				}
			}
			if len(stack) == 0 {
				root = node
			} else {
				parent := stack[len(stack)-1]
				parent.Children = append(parent.Children, node)
			}
			stack = append(stack, node)
		case xml.EndElement:
			if len(stack) == 0 {
				return nil, errors.New("unexpected closing tag")
			}
			stack = stack[:len(stack)-1]
		case xml.CharData:
			if len(stack) > 0 {
				textNode := &xmlNode{Text: string(t)}
				stack[len(stack)-1].Children = append(stack[len(stack)-1].Children, textNode)
			}
		}
	}
	if root == nil {
		return nil, errors.New("empty XML document")
	}
	return root, nil
}

// canonicalizeNode implements Exclusive XML Canonicalization (http://www.w3.org/2001/10/xml-exc-c14n#).
func canonicalizeNode(node, skip *xmlNode, ancestorNS map[string]string) []byte {
	var buf bytes.Buffer
	writeC14N(&buf, node, skip, ancestorNS, map[string]string{})
	return buf.Bytes()
}

func writeC14N(buf *bytes.Buffer, node, skip *xmlNode, inScopeNS, renderedNS map[string]string) {
	if node == nil || node == skip {
		return
	}
	if node.Name.Local == "" {
		// Text node
		writeEscapedText(buf, node.Text)
		return
	}

	// Merge namespaces declared on this node into current scope
	curScope := make(map[string]string, len(inScopeNS)+len(node.Namespaces))
	for k, v := range inScopeNS {
		curScope[k] = v
	}
	for k, v := range node.Namespaces {
		curScope[k] = v
	}

	// Exclusive C14N: determine prefixes visibly utilized by this element or its attributes.
	utilized := map[string]bool{node.Prefix: true}
	for _, a := range node.Attrs {
		if a.Name.Space != "" {
			utilized[a.Name.Space] = true
		}
	}

	// Collect namespace declarations that must be rendered on this element.
	type nsDecl struct{ prefix, uri string }
	var nsToRender []nsDecl
	nextRendered := make(map[string]string, len(renderedNS)+len(utilized))
	for k, v := range renderedNS {
		nextRendered[k] = v
	}
	for p := range utilized {
		uri, exists := curScope[p]
		if !exists {
			continue
		}
		if prevURI, ok := renderedNS[p]; !ok || prevURI != uri {
			if p == "" && uri == "" && !ok {
				continue
			}
			nsToRender = append(nsToRender, nsDecl{prefix: p, uri: uri})
			nextRendered[p] = uri
		}
	}
	sort.Slice(nsToRender, func(i, j int) bool { return nsToRender[i].prefix < nsToRender[j].prefix })

	// Sort attributes by (namespace URI, local name) per C14N.
	attrs := make([]xml.Attr, len(node.Attrs))
	copy(attrs, node.Attrs)
	sort.Slice(attrs, func(i, j int) bool {
		ui := curScope[attrs[i].Name.Space]
		uj := curScope[attrs[j].Name.Space]
		if ui != uj {
			return ui < uj
		}
		return attrs[i].Name.Local < attrs[j].Name.Local
	})

	tagName := node.Name.Local
	if node.Prefix != "" {
		tagName = node.Prefix + ":" + tagName
	}
	buf.WriteByte('<')
	buf.WriteString(tagName)

	for _, ns := range nsToRender {
		if ns.prefix == "" {
			buf.WriteString(` xmlns="`)
		} else {
			buf.WriteString(` xmlns:` + ns.prefix + `="`)
		}
		writeEscapedAttr(buf, ns.uri)
		buf.WriteByte('"')
	}
	for _, a := range attrs {
		buf.WriteByte(' ')
		if a.Name.Space != "" {
			buf.WriteString(a.Name.Space + ":" + a.Name.Local)
		} else {
			buf.WriteString(a.Name.Local)
		}
		buf.WriteString(`="`)
		writeEscapedAttr(buf, a.Value)
		buf.WriteByte('"')
	}
	buf.WriteByte('>')

	for _, ch := range node.Children {
		writeC14N(buf, ch, skip, curScope, nextRendered)
	}

	buf.WriteString("</")
	buf.WriteString(tagName)
	buf.WriteByte('>')
}

func collectVisibleNS(root, target *xmlNode) map[string]string {
	var path []*xmlNode
	var dfs func(cur *xmlNode) bool
	dfs = func(cur *xmlNode) bool {
		if cur == nil {
			return false
		}
		path = append(path, cur)
		if cur == target {
			return true
		}
		for _, ch := range cur.Children {
			if dfs(ch) {
				return true
			}
		}
		path = path[:len(path)-1]
		return false
	}
	dfs(root)

	ns := make(map[string]string)
	for _, n := range path {
		if n == target {
			break
		}
		for k, v := range n.Namespaces {
			ns[k] = v
		}
	}
	return ns
}

func findFirstElement(cur *xmlNode, local, nsURI string) *xmlNode {
	return findFirstElementScoped(cur, local, nsURI, map[string]string{})
}

func findFirstElementScoped(cur *xmlNode, local, nsURI string, scope map[string]string) *xmlNode {
	if cur == nil || cur.Name.Local == "" {
		return nil
	}
	next := make(map[string]string, len(scope)+len(cur.Namespaces))
	for k, v := range scope {
		next[k] = v
	}
	for k, v := range cur.Namespaces {
		next[k] = v
	}
	if cur.Name.Local == local && (nsURI == "" || next[cur.Prefix] == nsURI) {
		return cur
	}
	for _, ch := range cur.Children {
		if found := findFirstElementScoped(ch, local, nsURI, next); found != nil {
			return found
		}
	}
	return nil
}

func findDirectChild(parent *xmlNode, local string) *xmlNode {
	for _, ch := range parent.Children {
		if ch.Name.Local == local {
			return ch
		}
	}
	return nil
}

func findByID(cur *xmlNode, id string) *xmlNode {
	if cur == nil || cur.Name.Local == "" {
		return nil
	}
	for _, a := range cur.Attrs {
		if (a.Name.Local == "ID" || a.Name.Local == "Id" || a.Name.Local == "id") && a.Value == id {
			return cur
		}
	}
	for _, ch := range cur.Children {
		if found := findByID(ch, id); found != nil {
			return found
		}
	}
	return nil
}

func getAttrValue(n *xmlNode, local string) string {
	for _, a := range n.Attrs {
		if a.Name.Local == local {
			return a.Value
		}
	}
	return ""
}

func collectText(n *xmlNode) string {
	var b strings.Builder
	for _, ch := range n.Children {
		if ch.Name.Local == "" {
			b.WriteString(ch.Text)
		}
	}
	return b.String()
}

func writeEscapedText(buf *bytes.Buffer, s string) {
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '&':
			buf.WriteString("&amp;")
		case '<':
			buf.WriteString("&lt;")
		case '>':
			buf.WriteString("&gt;")
		case '\r':
			buf.WriteString("&#xD;")
		default:
			buf.WriteByte(s[i])
		}
	}
}

func writeEscapedAttr(buf *bytes.Buffer, s string) {
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '&':
			buf.WriteString("&amp;")
		case '<':
			buf.WriteString("&lt;")
		case '"':
			buf.WriteString("&quot;")
		case '\t':
			buf.WriteString("&#x9;")
		case '\n':
			buf.WriteString("&#xA;")
		case '\r':
			buf.WriteString("&#xD;")
		default:
			buf.WriteByte(s[i])
		}
	}
}

func cleanWhitespace(s string) string {
	return strings.Map(func(r rune) rune {
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			return -1
		}
		return r
	}, s)
}
