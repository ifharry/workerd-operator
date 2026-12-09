package grpcweb

import (
	"strings"
	"time"

	"google.golang.org/protobuf/proto"

	"github.com/ifharry/workerd-operator/api/internal/auth"
	pb "github.com/ifharry/workerd-operator/api/internal/grpcweb/workerdv1"
	"github.com/ifharry/workerd-operator/api/internal/uiapi"
)

func (h *Handler) registerPlatformService() {
	const svc = "PlatformService"
	h.register(svc, "GetBranding", rpcEntry{
		public: true,
		newReq: func() proto.Message { return &pb.GetBrandingRequest{} },
		invoke: h.platformGetBranding,
	})
	h.register(svc, "UpdateBranding", rpcEntry{
		adminOnly: true,
		mutating:  true,
		newReq:    func() proto.Message { return &pb.UpdateBrandingRequest{} },
		invoke:    h.platformUpdateBranding,
	})
	h.register(svc, "GetAuthProviders", rpcEntry{
		public: true,
		newReq: func() proto.Message { return &pb.GetAuthProvidersRequest{} },
		invoke: h.platformGetAuthProviders,
	})
	h.register(svc, "GetCurrentUser", rpcEntry{
		public: true,
		newReq: func() proto.Message { return &pb.GetCurrentUserRequest{} },
		invoke: h.platformGetCurrentUser,
	})
	h.register(svc, "Login", rpcEntry{
		public: true,
		newReq: func() proto.Message { return &pb.LoginRequest{} },
		invoke: h.platformLogin,
	})
	h.register(svc, "Logout", rpcEntry{
		public: true,
		newReq: func() proto.Message { return &pb.LogoutRequest{} },
		invoke: h.platformLogout,
	})
	h.register(svc, "ListUsers", rpcEntry{
		adminOnly: true,
		newReq:    func() proto.Message { return &pb.ListUsersRequest{} },
		invoke:    h.platformListUsers,
	})
	h.register(svc, "CreateUser", rpcEntry{
		adminOnly: true,
		mutating:  true,
		newReq:    func() proto.Message { return &pb.CreateUserRequest{} },
		invoke:    h.platformCreateUser,
	})
	h.register(svc, "UpdateUser", rpcEntry{
		adminOnly: true,
		mutating:  true,
		newReq:    func() proto.Message { return &pb.UpdateUserRequest{} },
		invoke:    h.platformUpdateUser,
	})
	h.register(svc, "DeleteUser", rpcEntry{
		adminOnly: true,
		mutating:  true,
		newReq:    func() proto.Message { return &pb.DeleteUserRequest{} },
		invoke:    h.platformDeleteUser,
	})
	h.register(svc, "ListTokens", rpcEntry{
		newReq: func() proto.Message { return &pb.ListTokensRequest{} },
		invoke: h.platformListTokens,
	})
	h.register(svc, "CreateToken", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.CreateTokenRequest{} },
		invoke:   h.platformCreateToken,
	})
	h.register(svc, "DeleteToken", rpcEntry{
		mutating: true,
		newReq:   func() proto.Message { return &pb.DeleteTokenRequest{} },
		invoke:   h.platformDeleteToken,
	})
}

func (h *Handler) platformGetBranding(_ *rpcContext, _ proto.Message) (proto.Message, error) {
	b := h.ui.GetBranding()
	return &pb.GetBrandingResponse{Branding: brandingToProto(b)}, nil
}

func (h *Handler) platformUpdateBranding(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.UpdateBrandingRequest)
	b := in.GetBranding()
	if b == nil {
		return nil, NewStatusError(CodeInvalidArgument, "branding payload is required")
	}
	saved, err := h.ui.UpdateBranding(uiapi.BrandingConfig{
		CompanyName:   b.GetCompanyName(),
		Tagline:       b.GetTagline(),
		LogoURL:       b.GetLogoUrl(),
		LogoDarkURL:   b.GetLogoDarkUrl(),
		FaviconURL:    b.GetFaviconUrl(),
		PrimaryDomain: b.GetPrimaryDomain(),
		AccentColor:   b.GetAccentColor(),
		SupportURL:    b.GetSupportUrl(),
	})
	if err != nil {
		return nil, NewStatusError(CodeInvalidArgument, err.Error())
	}
	return &pb.UpdateBrandingResponse{Branding: brandingToProto(saved)}, nil
}

func (h *Handler) platformGetAuthProviders(_ *rpcContext, _ proto.Message) (proto.Message, error) {
	mode := "optional"
	enabled := false
	if h.auth != nil {
		mode = h.auth.AuthMode()
		enabled = h.auth.AuthEnabled()
	}
	return &pb.GetAuthProvidersResponse{
		AuthEnabled: enabled,
		AuthMode:    mode,
		Local:       true,
		Oidc: &pb.OIDCProviderInfo{
			Enabled:  h.cfg.OIDCEnabled,
			Name:     h.cfg.OIDCName,
			LoginUrl: "/auth/oidc/login",
		},
		Saml: &pb.SAMLProviderInfo{
			Enabled:     h.cfg.SAMLEnabled,
			Name:        h.cfg.SAMLName,
			LoginUrl:    "/auth/saml/login",
			MetadataUrl: "/auth/saml/metadata",
		},
	}, nil
}

func (h *Handler) platformGetCurrentUser(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	enabled := h.auth != nil && h.auth.AuthEnabled()
	if rc.principal == nil {
		return &pb.GetCurrentUserResponse{
			Authenticated: false,
			AuthEnabled:   enabled,
		}, nil
	}
	return &pb.GetCurrentUserResponse{
		Authenticated: true,
		AuthEnabled:   enabled,
		User:          userToProto(rc.principal.User),
	}, nil
}

func (h *Handler) platformLogin(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.LoginRequest)
	if h.auth == nil {
		return nil, NewStatusError(CodeFailedPrecondition, "auth manager not configured")
	}
	u, ok := h.auth.AuthenticateLocal(in.GetUsername(), in.GetPassword())
	if !ok {
		return nil, NewStatusError(CodeUnauthenticated, "invalid username or password")
	}
	h.auth.CreateSession(rc.w, rc.r, *u)
	return &pb.LoginResponse{User: userToProto(*u)}, nil
}

func (h *Handler) platformLogout(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	if h.auth != nil {
		h.auth.ClearSession(rc.w, rc.r)
	}
	return &pb.LogoutResponse{Ok: true}, nil
}

func (h *Handler) platformListUsers(_ *rpcContext, _ proto.Message) (proto.Message, error) {
	if h.auth == nil {
		return &pb.ListUsersResponse{}, nil
	}
	users := h.auth.ListUsers()
	out := make([]*pb.UserInfo, 0, len(users))
	for _, u := range users {
		out = append(out, userToProto(u))
	}
	return &pb.ListUsersResponse{Users: out}, nil
}

func (h *Handler) platformCreateUser(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.CreateUserRequest)
	if h.auth == nil {
		return nil, NewStatusError(CodeFailedPrecondition, "auth manager not configured")
	}
	u, err := h.auth.CreateLocalUser(in.GetUsername(), in.GetEmail(), in.GetDisplayName(), in.GetPassword(), in.GetRole())
	if err != nil {
		if strings.Contains(err.Error(), "already exists") {
			return nil, NewStatusError(CodeAlreadyExists, err.Error())
		}
		return nil, NewStatusError(CodeInvalidArgument, err.Error())
	}
	return &pb.CreateUserResponse{User: userToProto(*u)}, nil
}

func (h *Handler) platformUpdateUser(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.UpdateUserRequest)
	if h.auth == nil {
		return nil, NewStatusError(CodeFailedPrecondition, "auth manager not configured")
	}
	var dn, role, pw *string
	if in.GetDisplayName() != "" {
		s := in.GetDisplayName()
		dn = &s
	}
	if in.GetRole() != "" {
		s := in.GetRole()
		role = &s
	}
	if in.GetPassword() != "" {
		s := in.GetPassword()
		pw = &s
	}
	u, err := h.auth.UpdateUser(in.GetId(), dn, role, pw)
	if err != nil {
		return nil, NewStatusError(CodeNotFound, err.Error())
	}
	return &pb.UpdateUserResponse{User: userToProto(*u)}, nil
}

func (h *Handler) platformDeleteUser(_ *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteUserRequest)
	if h.auth == nil {
		return nil, NewStatusError(CodeFailedPrecondition, "auth manager not configured")
	}
	if err := h.auth.DeleteUser(in.GetId()); err != nil {
		return nil, NewStatusError(CodeNotFound, err.Error())
	}
	return &pb.DeleteUserResponse{Deleted: true}, nil
}

func (h *Handler) platformListTokens(rc *rpcContext, _ proto.Message) (proto.Message, error) {
	if h.auth == nil {
		return &pb.ListTokensResponse{}, nil
	}
	p := h.effectivePrincipal(rc)
	tokens := h.auth.ListPersonalTokens(p.User.ID, p.User.Role == auth.RoleAdmin)
	out := make([]*pb.APITokenInfo, 0, len(tokens))
	for _, t := range tokens {
		out = append(out, tokenToProto(t))
	}
	return &pb.ListTokensResponse{Tokens: out}, nil
}

func (h *Handler) platformCreateToken(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.CreateTokenRequest)
	if h.auth == nil {
		return nil, NewStatusError(CodeFailedPrecondition, "auth manager not configured")
	}
	p := h.effectivePrincipal(rc)
	pat, secret, err := h.auth.CreatePersonalToken(p.User, in.GetName(), int(in.GetExpiresInDays()))
	if err != nil {
		return nil, NewStatusError(CodeInvalidArgument, err.Error())
	}
	return &pb.CreateTokenResponse{
		Token:  tokenToProto(*pat),
		Secret: secret,
	}, nil
}

func (h *Handler) platformDeleteToken(rc *rpcContext, req proto.Message) (proto.Message, error) {
	in := req.(*pb.DeleteTokenRequest)
	if h.auth == nil {
		return nil, NewStatusError(CodeFailedPrecondition, "auth manager not configured")
	}
	p := h.effectivePrincipal(rc)
	if err := h.auth.DeletePersonalToken(in.GetId(), p.User.ID, p.User.Role == auth.RoleAdmin); err != nil {
		if err.Error() == "forbidden" {
			return nil, NewStatusError(CodePermissionDenied, err.Error())
		}
		return nil, NewStatusError(CodeNotFound, err.Error())
	}
	return &pb.DeleteTokenResponse{Deleted: true}, nil
}

func brandingToProto(b uiapi.BrandingConfig) *pb.BrandingConfig {
	return &pb.BrandingConfig{
		CompanyName:   b.CompanyName,
		Tagline:       b.Tagline,
		LogoUrl:       b.LogoURL,
		LogoDarkUrl:   b.LogoDarkURL,
		FaviconUrl:    b.FaviconURL,
		PrimaryDomain: b.PrimaryDomain,
		AccentColor:   b.AccentColor,
		SupportUrl:    b.SupportURL,
		UpdatedAt:     b.UpdatedAt,
	}
}

func userToProto(u auth.User) *pb.UserInfo {
	ts := ""
	if !u.CreatedAt.IsZero() {
		ts = u.CreatedAt.UTC().Format(time.RFC3339)
	}
	return &pb.UserInfo{
		Id:          u.ID,
		Username:    u.Username,
		Email:       u.Email,
		DisplayName: u.DisplayName,
		Role:        u.Role,
		Provider:    u.Provider,
		Groups:      u.Groups,
		CreatedAt:   ts,
	}
}

func tokenToProto(t auth.PersonalToken) *pb.APITokenInfo {
	info := &pb.APITokenInfo{
		Id:        t.ID,
		Name:      t.Name,
		Prefix:    t.Prefix,
		Role:      t.Role,
		CreatedAt: t.CreatedAt.UTC().Format(time.RFC3339),
	}
	if t.ExpiresAt != nil {
		info.ExpiresAt = t.ExpiresAt.UTC().Format(time.RFC3339)
	}
	if t.LastUsedAt != nil {
		info.LastUsedAt = t.LastUsedAt.UTC().Format(time.RFC3339)
	}
	return info
}
