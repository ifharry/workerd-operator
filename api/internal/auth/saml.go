package auth

import (
	"bytes"
	"compress/flate"
	"encoding/base64"
	"encoding/xml"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// HandleSAML routes /auth/saml/metadata, /auth/saml/login, and /auth/saml/acs.
func (m *Manager) HandleSAML(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/auth/saml/metadata":
		if r.Method == http.MethodGet {
			m.handleSAMLMetadata(w, r)
			return
		}
	case "/auth/saml/login":
		if r.Method == http.MethodGet {
			m.handleSAMLLogin(w, r)
			return
		}
	case "/auth/saml/acs":
		if r.Method == http.MethodPost {
			m.handleSAMLACS(w, r)
			return
		}
	}
	writeJSON(w, http.StatusNotFound, map[string]any{"error": "saml route not found"})
}

func (m *Manager) handleSAMLMetadata(w http.ResponseWriter, _ *http.Request) {
	entityID := m.cfg.SAMLEntityID
	acsURL := m.cfg.SAMLACSURL
	meta := fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<md:EntityDescriptor xmlns:md="urn:oasis:names:tc:SAML:2.0:metadata" entityID="%s">
  <md:SPSSODescriptor AuthnRequestsSigned="false" WantAssertionsSigned="true" protocolSupportEnumeration="urn:oasis:names:tc:SAML:2.0:protocol">
    <md:NameIDFormat>urn:oasis:names:tc:SAML:1.1:nameid-format:emailAddress</md:NameIDFormat>
    <md:AssertionConsumerService Binding="urn:oasis:names:tc:SAML:2.0:bindings:HTTP-POST" Location="%s" index="0" isDefault="true"/>
  </md:SPSSODescriptor>
</md:EntityDescriptor>`, xmlEscapeAttr(entityID), xmlEscapeAttr(acsURL))

	w.Header().Set("Content-Type", "application/samlmetadata+xml; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(meta))
}

func (m *Manager) handleSAMLLogin(w http.ResponseWriter, r *http.Request) {
	if !m.cfg.SAMLEnabled || m.cfg.SAMLIDPSSOURL == "" {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "SAML 2.0 SSO is not configured"})
		return
	}

	reqID := "id-" + randomHex(16)
	issueInstant := time.Now().UTC().Format(time.RFC3339)
	nextURL := sanitizeNextURL(r.URL.Query().Get("next"))

	m.mu.Lock()
	m.samlPending[reqID] = &samlPendingRequest{
		ID:        reqID,
		NextURL:   nextURL,
		ExpiresAt: time.Now().UTC().Add(10 * time.Minute),
	}
	m.mu.Unlock()

	authnReq := fmt.Sprintf(
		`<samlp:AuthnRequest xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol" xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion" ID="%s" Version="2.0" IssueInstant="%s" Destination="%s" AssertionConsumerServiceURL="%s" ProtocolBinding="urn:oasis:names:tc:SAML:2.0:bindings:HTTP-POST"><saml:Issuer>%s</saml:Issuer></samlp:AuthnRequest>`,
		reqID, issueInstant, xmlEscapeAttr(m.cfg.SAMLIDPSSOURL), xmlEscapeAttr(m.cfg.SAMLACSURL), xmlEscapeAttr(m.cfg.SAMLEntityID),
	)

	var deflated bytes.Buffer
	fw, _ := flate.NewWriter(&deflated, flate.DefaultCompression)
	_, _ = fw.Write([]byte(authnReq))
	_ = fw.Close()
	encodedReq := base64.StdEncoding.EncodeToString(deflated.Bytes())

	u, err := url.Parse(m.cfg.SAMLIDPSSOURL)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "invalid SAML_IDP_SSO_URL"})
		return
	}
	q := u.Query()
	q.Set("SAMLRequest", encodedReq)
	q.Set("RelayState", nextURL)
	u.RawQuery = q.Encode()

	http.Redirect(w, r, u.String(), http.StatusFound)
}

type samlResponseDoc struct {
	XMLName      xml.Name `xml:"Response"`
	ID           string   `xml:"ID,attr"`
	InResponseTo string   `xml:"InResponseTo,attr"`
	Status       struct {
		StatusCode struct {
			Value string `xml:"Value,attr"`
		} `xml:"StatusCode"`
	} `xml:"Status"`
	Assertion struct {
		ID      string `xml:"ID,attr"`
		Subject struct {
			NameID              string `xml:"NameID"`
			SubjectConfirmation struct {
				Data struct {
					InResponseTo string `xml:"InResponseTo,attr"`
					NotOnOrAfter string `xml:"NotOnOrAfter,attr"`
					Recipient    string `xml:"Recipient,attr"`
				} `xml:"SubjectConfirmationData"`
			} `xml:"SubjectConfirmation"`
		} `xml:"Subject"`
		Conditions struct {
			NotBefore           string `xml:"NotBefore,attr"`
			NotOnOrAfter        string `xml:"NotOnOrAfter,attr"`
			AudienceRestriction struct {
				Audiences []string `xml:"Audience"`
			} `xml:"AudienceRestriction"`
		} `xml:"Conditions"`
		AttributeStatement struct {
			Attributes []struct {
				Name   string   `xml:"Name,attr"`
				Values []string `xml:"AttributeValue"`
			} `xml:"Attribute"`
		} `xml:"AttributeStatement"`
	} `xml:"Assertion"`
}

func (m *Manager) handleSAMLACS(w http.ResponseWriter, r *http.Request) {
	if !m.cfg.SAMLEnabled {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "SAML 2.0 SSO is not configured"})
		return
	}
	_ = r.ParseForm()
	rawB64 := strings.TrimSpace(r.FormValue("SAMLResponse"))
	relayState := sanitizeNextURL(r.FormValue("RelayState"))
	if rawB64 == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "missing SAMLResponse"})
		return
	}

	rawXML, err := base64.StdEncoding.DecodeString(rawB64)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid base64 SAMLResponse"})
		return
	}

	// 1. Verify XML Digital Signature against configured IdP X.509 certificate
	cert, err := ParsePEMCertificate(m.cfg.SAMLIDPCertPEM)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "invalid SAML_IDP_CERT_PEM: " + err.Error()})
		return
	}
	if err := VerifyXMLSignature(rawXML, cert); err != nil {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "SAML signature verification failed: " + err.Error()})
		return
	}

	// 2. Parse SAML Response fields
	var doc samlResponseDoc
	if err := xml.Unmarshal(rawXML, &doc); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "malformed SAMLResponse XML: " + err.Error()})
		return
	}
	if doc.Status.StatusCode.Value != "" && !strings.HasSuffix(doc.Status.StatusCode.Value, ":Success") {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "SAML IdP returned non-success status: " + doc.Status.StatusCode.Value})
		return
	}

	// 3. Validate InResponseTo when present
	inRespTo := nonEmpty(doc.InResponseTo, doc.Assertion.Subject.SubjectConfirmation.Data.InResponseTo)
	if inRespTo != "" {
		m.mu.Lock()
		pending, ok := m.samlPending[inRespTo]
		delete(m.samlPending, inRespTo)
		m.mu.Unlock()
		if !ok || time.Now().UTC().After(pending.ExpiresAt) {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "invalid or expired SAML InResponseTo"})
			return
		}
		if relayState == "/" && pending.NextURL != "" {
			relayState = pending.NextURL
		}
	}

	// 4. Validate Conditions (NotBefore, NotOnOrAfter, Audience)
	now := time.Now().UTC()
	const clockSkew = 60 * time.Second
	if nb := strings.TrimSpace(doc.Assertion.Conditions.NotBefore); nb != "" {
		t, err := time.Parse(time.RFC3339, nb)
		if err != nil || now.Add(clockSkew).Before(t) {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "SAML assertion not yet valid (NotBefore)"})
			return
		}
	}
	if noa := strings.TrimSpace(doc.Assertion.Conditions.NotOnOrAfter); noa != "" {
		t, err := time.Parse(time.RFC3339, noa)
		if err != nil || now.Add(-clockSkew).After(t) {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "SAML assertion expired (NotOnOrAfter)"})
			return
		}
	}
	if len(doc.Assertion.Conditions.AudienceRestriction.Audiences) > 0 && m.cfg.SAMLEntityID != "" {
		matched := false
		for _, aud := range doc.Assertion.Conditions.AudienceRestriction.Audiences {
			if strings.TrimSpace(aud) == m.cfg.SAMLEntityID {
				matched = true
				break
			}
		}
		if !matched {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "SAML audience restriction mismatch"})
			return
		}
	}

	// 5. Extract NameID & Attributes (email, name, groups)
	nameID := strings.TrimSpace(doc.Assertion.Subject.NameID)
	email := ""
	displayName := ""
	var groups []string

	for _, attr := range doc.Assertion.AttributeStatement.Attributes {
		lower := strings.ToLower(attr.Name)
		switch {
		case lower == strings.ToLower(m.cfg.SAMLGroupsAttr) || strings.HasSuffix(lower, "/groups") || lower == "memberof":
			for _, v := range attr.Values {
				if s := strings.TrimSpace(v); s != "" {
					groups = append(groups, s)
				}
			}
		case lower == "email" || lower == "mail" || strings.HasSuffix(lower, "/emailaddress"):
			if len(attr.Values) > 0 {
				email = strings.TrimSpace(attr.Values[0])
			}
		case lower == "name" || lower == "displayname" || strings.HasSuffix(lower, "/displayname"):
			if len(attr.Values) > 0 {
				displayName = strings.TrimSpace(attr.Values[0])
			}
		}
	}

	if email == "" && strings.Contains(nameID, "@") {
		email = nameID
	}
	username := nonEmpty(nameID, email)
	if username == "" {
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "SAML assertion missing NameID"})
		return
	}

	role := MapGroupsToRole(groups, m.cfg.SAMLAdminGroups, m.cfg.SAMLDevGroups)
	user := m.UpsertFederatedUser("saml", username, email, displayName, role, groups)
	m.CreateSession(w, r, user)

	http.Redirect(w, r, relayState, http.StatusFound)
}

func xmlEscapeAttr(s string) string {
	var b bytes.Buffer
	_ = xml.EscapeText(&b, []byte(s))
	return b.String()
}
