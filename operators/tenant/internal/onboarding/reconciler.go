/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package onboarding

import (
	"context"
	"errors"
	"fmt"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/tools/events"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/blueprint"
)

// Reasons of the AdminProvisioned condition.
const (
	ReasonWaitingForTenantReady  = "WaitingForTenantReady"
	ReasonNoProvisionHook        = "NoProvisionHook"
	ReasonOnboardingHookConflict = "OnboardingHookConflict"
	ReasonSmokeCheckFailed       = "SmokeCheckFailed"
	ReasonProvisionFailed        = "ProvisionFailed"
	ReasonProvisionRejected      = "ProvisionRejected"
	ReasonSecretConflict         = "SecretConflict"
	ReasonInvitationPending      = "InvitationPending"
	ReasonInvitationFailed       = "InvitationFailed"
	ReasonInvitationSent         = "InvitationSent"
	ReasonInvitationNotSent      = "InvitationNotSent"
	ReasonAdminActivated         = "AdminActivated"
)

// Events on the Tenant. Their notes name Secrets and blueprints, never a value or spec.admin.
const (
	EventInvitationNotSent = "InvitationNotSent"
	EventResendIgnored     = "ResendIgnored"
)

// Default poll bounds of the adminStatus hook: clamp(age/10, 30s, 10m).
const (
	DefaultPollMin = 30 * time.Second
	DefaultPollMax = 10 * time.Minute
)

// maxActions bounds one pass; the longest path, provision to invite to Secret delete, needs 7.
const maxActions = 12

// Reconciler runs TP reconcile step 8 for one Tenant. Every write is a status merge patch of the
// onboarding fields only, or a write to the Secret InviteSecretName in the tenant namespace.
type Reconciler struct {
	// Client writes the Tenant status, the invite Secret and nothing else.
	Client client.Client
	// APIReader reads the Tenant and the invite Secret live.
	APIReader  client.Reader
	Hooks      HookClient
	Recorder   events.EventRecorder
	RootDomain string

	PollMin, PollMax time.Duration
	Now              func() time.Time
}

// pass is one Reconcile's view of a Tenant.
type pass struct {
	r      *Reconciler
	t      *tlmv1alpha1.Tenant
	hooks  blueprint.Hooks
	hookEr error
	secret *corev1.Secret
	state  State
	resend string
}

// Reconcile drives the bootstrap one step at a time from persisted state.
func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	t := &tlmv1alpha1.Tenant{}
	if err := r.APIReader.Get(ctx, req.NamespacedName, t); err != nil {
		if apierrors.IsNotFound(err) {
			forgetTenant(req.Name)
		}
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	// A Tenant being deleted gets no hook call; its series go once it is gone.
	if !t.DeletionTimestamp.IsZero() {
		return ctrl.Result{}, nil
	}
	bps := &tlmv1alpha1.ServiceBlueprintList{}
	if err := r.Client.List(ctx, bps); err != nil {
		return ctrl.Result{}, fmt.Errorf("listing ServiceBlueprints: %w", err)
	}
	catalog := make(map[string]*tlmv1alpha1.ServiceBlueprint, len(bps.Items))
	for i := range bps.Items {
		catalog[bps.Items[i].Name] = &bps.Items[i]
	}
	p := &pass{r: r, t: t, resend: resendValue(t.Annotations[tlmv1alpha1.AnnotationResendInvite])}
	p.hooks, p.hookEr = blueprint.ResolveHooks(catalog, blueprint.Resolve(catalog, t).Applicable)
	if err := p.observe(ctx); err != nil {
		return ctrl.Result{}, err
	}
	if err := p.refreshGeneration(ctx); err != nil {
		return ctrl.Result{}, err
	}
	for range maxActions {
		act := Decide(p.state)
		res, err := p.run(ctx, act)
		if err != nil || endsPass[act] {
			return res, err
		}
		if err := p.observe(ctx); err != nil {
			return ctrl.Result{}, err
		}
	}
	return ctrl.Result{}, errors.New("onboarding took more steps than any path needs")
}

// observe fills the state from the Tenant and the invite Secret. SmokePassed survives it.
func (p *pass) observe(ctx context.Context) error {
	st := &p.t.Status
	cond := meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned)
	s := State{
		HookConflict:     p.hookEr != nil,
		HasProvisionHook: p.hooks.Provision != nil,
		HasInviteHook:    p.hooks.Invite != nil,
		HasStatusHook:    p.hooks.Status != nil,
		Provisioned:      st.AdminProvisioned,
		InvitationSent:   st.InvitationSent,
		Activated:        st.AdminActivated,
		ResendPending:    p.resend != "" && p.resend != st.InviteResendHandled,
		NotSentRecorded:  cond != nil && cond.Reason == ReasonInvitationNotSent,
		TenantReady:      meta.IsStatusConditionTrue(st.Conditions, tlmv1alpha1.TenantConditionTenantReady),
		SmokePassed:      p.state.SmokePassed,
	}
	sec, state, err := p.r.readInviteSecret(ctx, p.t)
	if err != nil {
		return err
	}
	p.secret, s.Secret = sec, state
	p.state = s
	return nil
}

// run executes one action. A nil error with a zero Result continues the pass unless the action ends it.
func (p *pass) run(ctx context.Context, act Action) (ctrl.Result, error) {
	switch act {
	case ActHookConflict:
		return ctrl.Result{}, p.condition(ctx, p.t.Status.AdminProvisioned, ReasonOnboardingHookConflict, p.hookEr.Error())
	case ActNoProvisionHook:
		return ctrl.Result{}, p.condition(ctx, p.t.Status.AdminProvisioned, ReasonNoProvisionHook,
			"no applicable ServiceBlueprint declares the provisionAdmin onboarding hook")
	case ActSecretConflict:
		msg := fmt.Sprintf("Secret %s exists and is not controlled by this Tenant", p.secretID())
		if err := p.condition(ctx, p.t.Status.AdminProvisioned, ReasonSecretConflict, msg); err != nil {
			return ctrl.Result{}, err
		}
		return ctrl.Result{}, errors.New(msg)
	case ActWaitTenantReady:
		return ctrl.Result{}, p.condition(ctx, false, ReasonWaitingForTenantReady, "waiting for TenantReady=True")
	case ActSmokeCheck:
		return ctrl.Result{}, p.smokeCheck(ctx)
	case ActMarkProvisioned:
		return ctrl.Result{}, p.markProvisioned(ctx)
	case ActProvision:
		return ctrl.Result{}, p.provision(ctx)
	case ActReissue:
		return ctrl.Result{}, p.reissue(ctx, stepReissue)
	case ActInvitationNotSent:
		return ctrl.Result{}, p.invitationNotSent(ctx)
	case ActInvite:
		return ctrl.Result{}, p.invite(ctx)
	case ActDeleteSecret:
		return ctrl.Result{}, p.deleteSecret(ctx)
	case ActResendEarly:
		p.event(EventResendIgnored, "the first invitation hasn't been sent yet; it goes out once the admin is provisioned")
		return ctrl.Result{}, p.record(ctx, func(st *tlmv1alpha1.TenantStatus) { st.InviteResendHandled = p.resend })
	case ActResendIgnored:
		p.event(EventResendIgnored, "the admin has already completed setup")
		return ctrl.Result{}, p.record(ctx, func(st *tlmv1alpha1.TenantStatus) { st.InviteResendHandled = p.resend })
	case ActResend:
		return ctrl.Result{}, p.reissue(ctx, stepResend)
	case ActPoll:
		return p.poll(ctx)
	case ActDone, ActIdle:
		return ctrl.Result{}, nil
	}
	return ctrl.Result{}, fmt.Errorf("unknown onboarding action %q", act)
}

func (p *pass) smokeCheck(ctx context.Context) error {
	host := p.host()
	path := p.hooks.Provision.SetupPath
	err := p.step(ctx, stepSmokeCheck, p.hooks.Provision.Blueprint, func(ctx context.Context) error {
		return p.r.Hooks.SmokeCheck(ctx, host, path)
	})
	if err != nil {
		msg := fmt.Sprintf("GET https://%s%s failed: %v", host, path, err)
		var un *UnavailableError
		if errors.As(err, &un) && un.Status != 0 {
			msg = fmt.Sprintf("GET https://%s%s returned %d", host, path, un.Status)
		}
		return errors.Join(p.condition(ctx, false, ReasonSmokeCheckFailed, msg), fmt.Errorf("smoke check: %w", err))
	}
	p.state.SmokePassed = true
	return nil
}

func (p *pass) markProvisioned(ctx context.Context) error {
	return p.record(ctx, func(st *tlmv1alpha1.TenantStatus) {
		st.AdminProvisioned = true
		p.setCondition(st, true, ReasonInvitationPending, "the admin exists; the invitation isn't sent yet")
	})
}

// provision creates the admin. A replay that returns no token asks for a fresh one: the first was
// never recorded, so it was never sent.
func (p *pass) provision(ctx context.Context) error {
	req, resp, err := p.callProvision(ctx, stepProvision, false)
	if err == nil && resp.State == StatePending && resp.SetupToken == "" {
		req, resp, err = p.callProvision(ctx, stepReissue, true)
	}
	if err != nil {
		reason := ReasonProvisionFailed
		if errors.Is(err, ErrRejected) {
			reason = ReasonProvisionRejected
		}
		return errors.Join(p.condition(ctx, false, reason, p.hookFailure("provisionAdmin", err)), fmt.Errorf("provisionAdmin: %w", err))
	}
	if resp.State == StateActive {
		return p.markActivated(ctx, true, "")
	}
	if err := p.saveSecret(ctx, req, resp); err != nil {
		return err
	}
	return p.markProvisioned(ctx)
}

// reissue gets a new token for an existing admin: when the Secret went missing, or for a resend.
func (p *pass) reissue(ctx context.Context, step string) error {
	req, resp, err := p.callProvision(ctx, step, true)
	if err != nil {
		return errors.Join(p.condition(ctx, true, ReasonInvitationFailed, "reissuing the setup link: "+p.hookFailure("provisionAdmin", err)),
			fmt.Errorf("provisionAdmin reissue: %w", err))
	}
	resend := ""
	if step == stepResend {
		resend = p.resend
	}
	if resp.State == StateActive {
		if step == stepResend {
			p.event(EventResendIgnored, "the admin has already completed setup")
		}
		return p.markActivated(ctx, true, resend)
	}
	if err := p.saveSecret(ctx, req, resp); err != nil {
		return err
	}
	return p.record(ctx, func(st *tlmv1alpha1.TenantStatus) {
		st.AdminProvisioned = true
		if step == stepResend {
			st.InvitationSent = false
			st.InviteResendHandled = resend
		}
		p.setCondition(st, true, ReasonInvitationPending, "a new setup link was issued; the invitation isn't sent yet")
	})
}

// callProvision returns the request it sent, so the invite Secret records the admin as provisioned.
func (p *pass) callProvision(ctx context.Context, step string, reissue bool) (ProvisionRequest, ProvisionResponse, error) {
	h := p.hooks.Provision
	a := p.t.Spec.Admin
	req := ProvisionRequest{FirstName: a.FirstName, LastName: a.LastName, Email: a.Email, Reissue: reissue, Fields: h.Fields}
	var resp ProvisionResponse
	err := p.step(ctx, step, h.Blueprint, func(ctx context.Context) error {
		var err error
		resp, err = p.r.Hooks.Provision(ctx, p.target(h.HookTarget), req, ProvisionKey(p.t.UID))
		return err
	})
	return req, resp, err
}

func (p *pass) invitationNotSent(ctx context.Context) error {
	p.event(EventInvitationNotSent, fmt.Sprintf(
		"no applicable ServiceBlueprint declares the inviteAdmin onboarding hook; deliver the setup link in Secret %s, key %s, by hand",
		p.secretID(), secretKeySetupURL))
	return p.condition(ctx, true, ReasonInvitationNotSent, fmt.Sprintf(
		"no applicable ServiceBlueprint declares the inviteAdmin onboarding hook; the setup link is in Secret %s, key %s%s",
		p.secretID(), secretKeySetupURL, p.activationNote()))
}

// invite addresses the admin stored with the token, not spec.admin: provisionAdmin created that one.
func (p *pass) invite(ctx context.Context) error {
	h := p.hooks.Invite
	d := p.secret.Data
	tok := string(d[secretKeyToken])
	req := InviteRequest{
		Email: string(d[secretKeyEmail]), FirstName: string(d[secretKeyFirstName]), LastName: string(d[secretKeyLastName]),
		TenantURL: schemeHTTPS + "://" + p.host(), SetupURL: string(p.secret.Data[secretKeySetupURL]),
		ExpiresAt: string(p.secret.Data[secretKeyExpiresAt]),
	}
	err := p.step(ctx, stepInvite, h.Blueprint, func(ctx context.Context) error {
		_, err := p.r.Hooks.Invite(ctx, p.target(*h), req, InviteKey(p.t.UID, tok))
		return err
	})
	if err != nil {
		return errors.Join(p.condition(ctx, true, ReasonInvitationFailed, p.hookFailure("inviteAdmin", err)), fmt.Errorf("inviteAdmin: %w", err))
	}
	sentAt := metav1.NewTime(p.r.now())
	return p.record(ctx, func(st *tlmv1alpha1.TenantStatus) {
		st.InvitationSent = true
		st.InvitationSentAt = &sentAt
		p.setCondition(st, true, ReasonInvitationSent, fmt.Sprintf("blueprint %s accepted the invitation%s", h.Blueprint, p.activationNote()))
	})
}

func (p *pass) poll(ctx context.Context) (ctrl.Result, error) {
	h := p.hooks.Status
	var state AdminState
	err := p.step(ctx, stepAdminStatus, h.Blueprint, func(ctx context.Context) error {
		var err error
		state, err = p.r.Hooks.AdminStatus(ctx, p.target(*h), ProvisionKey(p.t.UID))
		return err
	})
	if err != nil {
		return ctrl.Result{}, fmt.Errorf("adminStatus: %w", err)
	}
	if state == StateActive {
		if err := p.markActivated(ctx, false, ""); err != nil {
			return ctrl.Result{}, err
		}
		if p.secret != nil {
			return ctrl.Result{}, p.deleteSecret(ctx)
		}
		return ctrl.Result{}, nil
	}
	after := p.pollInterval()
	logf.FromContext(ctx).V(1).Info("the admin hasn't completed setup yet", "pollAfter", after.String())
	return ctrl.Result{RequeueAfter: after}, nil
}

// pollInterval is clamp(age/10, PollMin, PollMax), age being the time since the last invitation
// (A15): the later of status.invitationSentAt and the AdminProvisioned condition's last transition.
// The condition stands in for Tenants invited before invitationSentAt existed.
func (p *pass) pollInterval() time.Duration {
	lo, hi := p.r.PollMin, p.r.PollMax
	if lo <= 0 {
		lo = DefaultPollMin
	}
	if hi < lo {
		hi = max(DefaultPollMax, lo)
	}
	var since time.Time
	if c := meta.FindStatusCondition(p.t.Status.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned); c != nil {
		since = c.LastTransitionTime.Time
	}
	if at := p.t.Status.InvitationSentAt; at != nil && at.After(since) {
		since = at.Time
	}
	age := time.Duration(0)
	if !since.IsZero() {
		age = p.r.now().Sub(since)
	}
	return min(max(age/10, lo), hi)
}

// markActivated records the terminal state. provisioned also records adminProvisioned, for an
// admin the app reports active on the first call.
func (p *pass) markActivated(ctx context.Context, provisioned bool, resend string) error {
	return p.record(ctx, func(st *tlmv1alpha1.TenantStatus) {
		if provisioned {
			st.AdminProvisioned = true
		}
		st.AdminActivated = true
		if resend != "" {
			st.InviteResendHandled = resend
		}
		p.setCondition(st, true, ReasonAdminActivated, "the admin has completed setup")
	})
}

// activationNote tells the reader whether TLM can observe the admin finishing setup.
func (p *pass) activationNote() string {
	if p.hooks.Status == nil {
		return "; activation isn't observable, because no applicable ServiceBlueprint declares the adminStatus hook"
	}
	return ""
}

func (p *pass) hookFailure(hook string, err error) string {
	return fmt.Sprintf("%s on blueprint %s: %v", hook, p.blueprintOf(hook), err)
}

func (p *pass) blueprintOf(hook string) string {
	switch {
	case hook == blueprint.HookProvisionAdmin && p.hooks.Provision != nil:
		return p.hooks.Provision.Blueprint
	case hook == blueprint.HookInviteAdmin && p.hooks.Invite != nil:
		return p.hooks.Invite.Blueprint
	}
	return ""
}

func (p *pass) target(h blueprint.HookTarget) Target {
	return Target{Blueprint: h.Blueprint, Namespace: tenantNamespace(p.t.Name), Path: h.Path, Port: h.ServicePort}
}

func (p *pass) host() string { return p.t.Spec.Subdomain + "." + p.r.RootDomain }

func (p *pass) secretID() string { return tenantNamespace(p.t.Name) + "/" + InviteSecretName }

// refreshGeneration moves an existing AdminProvisioned condition to the Tenant's generation, so every
// condition reports the generation it was computed for, even when nothing else changes.
func (p *pass) refreshGeneration(ctx context.Context) error {
	c := meta.FindStatusCondition(p.t.Status.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned)
	if c == nil || c.ObservedGeneration == p.t.Generation {
		return nil
	}
	return p.record(ctx, func(st *tlmv1alpha1.TenantStatus) {
		if c := meta.FindStatusCondition(st.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned); c != nil {
			c.ObservedGeneration = p.t.Generation
		}
	})
}

// condition records only the AdminProvisioned condition.
func (p *pass) condition(ctx context.Context, status bool, reason, msg string) error {
	return p.record(ctx, func(st *tlmv1alpha1.TenantStatus) { p.setCondition(st, status, reason, msg) })
}

func (p *pass) setCondition(st *tlmv1alpha1.TenantStatus, status bool, reason, msg string) {
	s := metav1.ConditionFalse
	if status {
		s = metav1.ConditionTrue
	}
	meta.SetStatusCondition(&st.Conditions, metav1.Condition{
		Type: tlmv1alpha1.TenantConditionAdminProvisioned, Status: s, Reason: reason, Message: msg,
		ObservedGeneration: p.t.Generation,
	})
}

// record applies mutate to the live Tenant status and patches it with an optimistic lock. On a
// conflict it re-reads and re-applies only mutate, so a hook call that already succeeded is never
// repeated. It writes nothing when mutate changes nothing.
func (p *pass) record(ctx context.Context, mutate func(*tlmv1alpha1.TenantStatus)) error {
	first := true
	err := retryOnConflict(func() error {
		live := p.t
		if !first {
			live = &tlmv1alpha1.Tenant{}
			if err := p.r.APIReader.Get(ctx, types.NamespacedName{Name: p.t.Name}, live); err != nil {
				return err
			}
		}
		first = false
		next := live.DeepCopy()
		mutate(&next.Status)
		if statusEqual(live.Status, next.Status) {
			p.t = live
			return nil
		}
		patch := client.MergeFromWithOptions(live, client.MergeFromWithOptimisticLock{})
		if err := p.r.Client.Status().Patch(ctx, next, patch, client.FieldOwner(FieldOwner)); err != nil {
			return err
		}
		p.t = next
		return nil
	})
	if err != nil {
		return fmt.Errorf("writing the Tenant's onboarding status: %w", err)
	}
	c := meta.FindStatusCondition(p.t.Status.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned)
	if c != nil {
		logf.FromContext(ctx).V(1).Info("onboarding status", "reason", c.Reason, "adminProvisioned", p.t.Status.AdminProvisioned,
			"invitationSent", p.t.Status.InvitationSent, "adminActivated", p.t.Status.AdminActivated)
	}
	return nil
}

func (p *pass) event(reason, note string) {
	if p.r.Recorder != nil {
		p.r.Recorder.Eventf(p.t, nil, corev1.EventTypeNormal, reason, "Onboard", "%s", note)
	}
}

func (r *Reconciler) now() time.Time {
	if r.Now != nil {
		return r.Now()
	}
	return time.Now()
}

func tenantNamespace(tenant string) string { return "tenant-" + tenant }
