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

// Package controller reconciles each Tenant into an ExtendedNamespace, one child CR per applicable
// ServiceBlueprint in dependsOn order, an HTTPRoute with its BackendTLSPolicies, and a status roll-up.
package controller

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"
	"sync"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/validation/field"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	"k8s.io/client-go/tools/events"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/blueprint"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/ingress"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

// errConfiguration means the catalog or the Tenant needs a fix. We return it so the workqueue
// backs off, and a blueprint or Tenant event retries at once.
var errConfiguration = errors.New("tenant configuration needs a change; see the Tenant's conditions")

// Reconciler reconciles a Tenant.
type Reconciler struct {
	client.Client
	// APIReader lists recorded child kinds that no blueprint names any more, without starting informers.
	APIReader client.Reader
	Scheme    *runtime.Scheme
	Mapper    meta.RESTMapper
	Config    config.Config
	Gateway   ingress.GatewayRef
	// Recorder emits Tenant events; nil records none.
	Recorder events.EventRecorder
	// Resync is how long a settled Tenant waits before its next pass; zero means DefaultResync.
	Resync time.Duration
	// DeletionBlockedAfter is how long a deletion waits before TenantReady says DeletionBlocked;
	// zero means DefaultDeletionBlockedAfter.
	DeletionBlockedAfter time.Duration

	watches *watchSet

	mu sync.Mutex
	// unknownFeaturesLogged holds, per Tenant name, the UID and generation whose unknown feature
	// keys we logged. A deleted Tenant's entry goes on its next reconcile.
	unknownFeaturesLogged map[string]loggedGeneration
}

// +kubebuilder:rbac:groups=tlm.quantaspace.com,resources=tenants,verbs=get;list;watch;patch
// +kubebuilder:rbac:groups=tlm.quantaspace.com,resources=tenants/status,verbs=get;patch
// +kubebuilder:rbac:groups=tlm.quantaspace.com,resources=tenants/finalizers,verbs=update
// +kubebuilder:rbac:groups=tlm.quantaspace.com,resources=serviceblueprints,verbs=get;list;watch
// +kubebuilder:rbac:groups=tlm.quantaspace.com,resources=extendednamespaces,verbs=get;list;watch;create;patch;delete
// The finalizer reads tenant-<t> live through the APIReader, so no namespace informer starts.
// +kubebuilder:rbac:groups="",resources=namespaces,verbs=get
// +kubebuilder:rbac:groups=gateway.networking.k8s.io,resources=httproutes;backendtlspolicies,verbs=get;list;watch;create;patch;delete
// +kubebuilder:rbac:groups=apps,resources=deployments;statefulsets,verbs=get;list;watch
// +kubebuilder:rbac:groups=events.k8s.io,resources=events,verbs=create;patch
// Secrets in tenant namespaces only, through the RoleBinding the extended namespace operator creates
// to the ClusterRole in config/tenant/rbac/tenant-secrets-clusterrole.yaml: no marker here.

// Reconcile drives one Tenant toward its desired state and writes its status.
func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	// We read the Tenant live: its stored status decides whether to write status and whether a
	// dependency's ServiceReady=True is persisted, and the cache can lag our own last status write.
	t := &tlmv1alpha1.Tenant{}
	if err := r.APIReader.Get(ctx, req.NamespacedName, t); err != nil {
		if apierrors.IsNotFound(err) {
			r.forgetUnknownFeatures(req.Name)
		}
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	// No ExtendedNamespace or child is written before the finalizer is stored.
	if t.DeletionTimestamp.IsZero() && !controllerutil.ContainsFinalizer(t, tlmv1alpha1.TenantFinalizer) {
		if _, err := r.setFinalizer(ctx, t, true); err != nil {
			return ctrl.Result{}, err
		}
		if t.DeletionTimestamp.IsZero() && !controllerutil.ContainsFinalizer(t, tlmv1alpha1.TenantFinalizer) {
			return ctrl.Result{}, nil // gone or re-created; its own events queue it again
		}
	}
	if !t.DeletionTimestamp.IsZero() {
		if !controllerutil.ContainsFinalizer(t, tlmv1alpha1.TenantFinalizer) {
			return ctrl.Result{}, nil
		}
		return r.finalize(ctx, t)
	}

	bps := &tlmv1alpha1.ServiceBlueprintList{}
	if err := r.List(ctx, bps); err != nil {
		return ctrl.Result{}, fmt.Errorf("listing ServiceBlueprints: %w", err)
	}
	run := newRun(r, t, bps.Items)
	r.logUnknownFeatures(ctx, t, run.catalog)

	in, err := run.converge(ctx)
	url := "https://" + t.Spec.Subdomain + "." + r.Config.RootDomain
	if run.subdomainHeldBy != "" {
		url = ""
	}
	if statusErr := r.writeStatus(ctx, t, in, url); statusErr != nil {
		return ctrl.Result{}, errors.Join(err, statusErr)
	}
	// Our own status write doesn't trigger a reconcile, so we come back for the unblocked dependents.
	// A configuration error elsewhere in the catalog must not hold them on its backoff; the next
	// pass returns it again. An API error still takes the backoff.
	if run.unpersisted && (err == nil || errors.Is(err, errConfiguration) && len(run.errs) == 0) {
		return ctrl.Result{RequeueAfter: unblockRequeue}, nil
	}
	if err != nil {
		return ctrl.Result{}, err
	}
	// We don't watch Secrets, so a generated Secret someone deleted comes back on this pass.
	return ctrl.Result{RequeueAfter: r.resync()}, nil
}

// DefaultResync is the pause between passes over a settled Tenant.
const DefaultResync = 5 * time.Minute

func (r *Reconciler) resync() time.Duration {
	if r.Resync <= 0 {
		return DefaultResync
	}
	return r.Resync
}

// unblockRequeue is the pause before creating dependents whose dependency just turned ready.
const unblockRequeue = 100 * time.Millisecond

// run holds one reconcile's view of a Tenant and its catalog.
type run struct {
	r       *Reconciler
	t       *tlmv1alpha1.Tenant
	catalog map[string]*tlmv1alpha1.ServiceBlueprint
	// applicable is sorted; invalid holds the blueprints with an invalid tenantSelector.
	applicable []string
	isApplic   map[string]bool
	invalid    map[string]error
	// secretOwners maps each generated Secret name to the blueprint that may create it.
	secretOwners map[string]string
	unmet        []blueprint.UnmetDependency
	// subdomainHeldBy names the older Tenant that holds this Tenant's subdomain, if any.
	subdomainHeldBy string

	targets   map[string]schema.GroupVersionKind
	targetErr map[string]readiness.Result
	// resolveFailed is set when the RESTMapper failed for a reason other than an unknown kind,
	// so a missing target must not be read as a kind change.
	resolveFailed bool

	cycleOf  map[string][]string
	outcomes map[string]readiness.Result
	children map[string]bool
	// namespaceNotOurs is set when another owner controls the Tenant's ExtendedNamespace, so
	// nothing in tenant-<t> is read as ours.
	namespaceNotOurs bool
	// unpersisted is set when NamespaceReady or a dependency's ServiceReady turned True in this
	// reconcile. What it unblocks waits until the status records it, so no child CR or route predates
	// the transition that allowed it.
	unpersisted bool

	errs      []error
	configErr bool
}

func newRun(r *Reconciler, t *tlmv1alpha1.Tenant, items []tlmv1alpha1.ServiceBlueprint) *run {
	rn := &run{
		r: r, t: t,
		catalog:   make(map[string]*tlmv1alpha1.ServiceBlueprint, len(items)),
		isApplic:  map[string]bool{},
		targets:   map[string]schema.GroupVersionKind{},
		targetErr: map[string]readiness.Result{},
		cycleOf:   map[string][]string{},
		outcomes:  map[string]readiness.Result{},
		children:  map[string]bool{},
	}
	for i := range items {
		rn.catalog[items[i].Name] = &items[i]
	}
	res := blueprint.Resolve(rn.catalog, t)
	rn.applicable, rn.invalid, rn.unmet = res.Applicable, res.InvalidSelector, res.Unmet
	for _, name := range rn.applicable {
		rn.isApplic[name] = true
	}
	rn.secretOwners = blueprint.SecretOwners(rn.catalog, rn.applicable)
	return rn
}

// namespaceSpec is what the Tenant asks of its ExtendedNamespace.
func (rn *run) namespaceSpec() namespaceSpec {
	return namespaceSpec{
		services:   rn.applicable,
		mailEgress: blueprint.MailEgress(rn.catalog, rn.applicable),
		hookPorts:  blueprint.HookPorts(rn.catalog, rn.applicable),
	}
}

// converge runs reconcile steps 2 to 7 and returns what the status needs.
func (rn *run) converge(ctx context.Context) (rollup.Inputs, error) {
	t := rn.t
	in := rollup.Inputs{Generation: t.Generation}

	rn.resolveTargets(ctx)
	recorded, existingEN, err := rn.r.recordedKinds(ctx, t)
	if err != nil {
		rn.errs = append(rn.errs, err)
		recorded = map[schema.GroupVersionKind]bool{}
	}
	kinds := maps.Clone(recorded)
	for _, gvk := range rn.targets {
		kinds[gvk] = true
	}
	in.Namespace, in.DesiredChanged, err = rn.r.applyExtendedNamespace(ctx, t, existingEN, rn.namespaceSpec(), kinds)
	rn.addErr(err)
	nsReady := in.Namespace.Status == metav1.ConditionTrue
	if nsReady && !meta.IsStatusConditionTrue(t.Status.Conditions, tlmv1alpha1.TenantConditionNamespaceReady) {
		nsReady, rn.unpersisted = false, true
	}
	rn.namespaceNotOurs = in.Namespace.Reason == rollup.ReasonNamespaceConflict

	rn.walk(ctx, nsReady)
	for _, name := range rn.applicable {
		in.Services = append(in.Services, rollup.ServiceOutcome{Blueprint: name, Result: rn.outcomes[name]})
	}

	if in.Namespace.Reason != rollup.ReasonNamespaceConflict && !rn.resolveFailed {
		remaining, err := rn.r.pruneChildren(ctx, t, kinds, rn.isApplic, rn.targets)
		rn.addErr(err)
		if err == nil {
			rn.rewriteKinds(ctx, existingEN, kinds, remaining)
		}
	}

	holder, err := rn.r.subdomainHolder(ctx, t)
	switch {
	case err != nil:
		rn.addErr(err)
		in.Ingress = rollup.Condition(tlmv1alpha1.TenantConditionIngressReady, false, rollup.ReasonApplyFailed, err.Error(), t.Generation)
	case holder != t.Name:
		rn.subdomainHeldBy = holder
		in.Ingress = rn.yieldSubdomain(ctx, holder)
	case nsReady:
		cond, inProgress, err := rn.r.reconcileIngress(ctx, t, rn.declaresIngress(), rn.routed())
		in.IngressInProgress = inProgress
		rn.addErr(err)
		in.Ingress = cond
	default:
		cond, inProgress, err := rn.r.observeIngress(ctx, t, rn.declaresIngress() && !rn.namespaceNotOurs)
		rn.addErr(err)
		in.Ingress, in.IngressInProgress = cond, inProgress
	}

	if len(rn.errs) > 0 {
		return in, errors.Join(rn.errs...)
	}
	if rn.configErr {
		return in, errConfiguration
	}
	return in, nil
}

func (rn *run) addErr(err error) {
	switch {
	case err == nil:
	case errors.Is(err, errConfiguration):
		rn.configErr = true
	default:
		rn.errs = append(rn.errs, err)
	}
}

// rewriteKinds drops a recorded kind once no child of it is left and no blueprint targets it.
func (rn *run) rewriteKinds(ctx context.Context, existingEN *tlmv1alpha1.ExtendedNamespace, applied, remaining map[schema.GroupVersionKind]bool) {
	want := maps.Clone(remaining)
	for _, gvk := range rn.targets {
		want[gvk] = true
	}
	if formatKinds(want) == formatKinds(applied) || (existingEN != nil && !metav1.IsControlledBy(existingEN, rn.t)) {
		return
	}
	_, _, err := rn.r.applyExtendedNamespace(ctx, rn.t, existingEN, rn.namespaceSpec(), want)
	rn.addErr(err)
}

// resolveTargets maps each applicable blueprint's target to a served kind and starts its watch.
func (rn *run) resolveTargets(ctx context.Context) {
	for _, name := range rn.applicable {
		target := rn.catalog[name].Spec.Target
		gv, err := schema.ParseGroupVersion(target.APIVersion)
		if err != nil {
			rn.targetErr[name] = failed(rollup.ReasonTargetKindNotServed, fmt.Sprintf("target %s %s: %v", target.APIVersion, target.Kind, err))
			continue
		}
		gvk := gv.WithKind(target.Kind)
		if _, err := rn.r.Mapper.RESTMapping(gvk.GroupKind(), gvk.Version); err != nil {
			if meta.IsNoMatchError(err) {
				rn.targetErr[name] = failed(rollup.ReasonTargetKindNotServed,
					fmt.Sprintf("target %s %s is not served by the API server", target.APIVersion, target.Kind))
				continue
			}
			rn.resolveFailed = true
			rn.errs = append(rn.errs, fmt.Errorf("resolving %s: %w", gvk, err))
			rn.targetErr[name] = failed(rollup.ReasonApplyFailed, fmt.Sprintf("resolving target %s %s: %v", target.APIVersion, target.Kind, err))
			continue
		}
		if err := rn.r.watches.Ensure(gvk, roleChild, rn.r.ownerHandler()); err != nil {
			rn.resolveFailed = true
			rn.errs = append(rn.errs, err)
			rn.targetErr[name] = failed(rollup.ReasonApplyFailed, err.Error())
			continue
		}
		rn.targets[name] = gvk
		logf.FromContext(ctx).V(1).Info("resolved target", "blueprint", name, "kind", gvk.Kind)
	}
}

// walk evaluates every applicable blueprint, dependencies first, so a dependent sees this
// reconcile's outcome of what it depends on.
func (rn *run) walk(ctx context.Context, nsReady bool) {
	edges := map[string][]string{}
	for _, name := range rn.applicable {
		edges[name] = rn.catalog[name].Spec.DependsOn
	}
	order, cycles := blueprint.Order(edges)
	for _, c := range cycles {
		for _, n := range c {
			rn.cycleOf[n] = c
		}
	}
	seq := slices.Clone(order)
	for _, name := range rn.applicable {
		if !slices.Contains(order, name) {
			seq = append(seq, name)
		}
	}
	for _, name := range seq {
		rn.outcomes[name] = rn.service(ctx, name, nsReady)
	}
}

func failed(reason, msg string) readiness.Result {
	return readiness.Result{Reason: reason, Message: msg}
}

// service decides, creates or updates, and evaluates one blueprint's child CR.
func (rn *run) service(ctx context.Context, name string, nsReady bool) readiness.Result {
	bp := rn.catalog[name]
	if res, stop := rn.staticChecks(name); stop {
		return res
	}
	spec, err := blueprint.Values(bp, blueprint.ValueContext{
		TenantName: rn.t.Name,
		PlanValues: rn.r.Config.Plans[rn.t.Spec.Plan],
		Features:   rn.t.Spec.Features,
		Blueprints: rn.catalog,
	})
	if err != nil {
		rn.configErr = true
		return failed(rollup.ReasonValueMappingFailed, "valueMapping: "+err.Error())
	}
	if res, ok := rn.targetErr[name]; ok {
		if res.Reason == rollup.ReasonTargetKindNotServed {
			rn.configErr = true
		}
		return res
	}
	// Until the namespace is ready we write no child, but a child that already exists still reports
	// its real readiness: a namespace we are re-provisioning doesn't stop running services.
	if !nsReady && rn.namespaceNotOurs {
		return failed(rollup.ReasonDependenciesNotReady, "waiting for NamespaceReady")
	}

	gvk := rn.targets[name]
	ns := tenantNamespace(rn.t.Name)
	id := fmt.Sprintf("%s %s/%s", gvk.Kind, ns, name)
	existing, found, err := rn.r.getObject(ctx, gvk, ns, name)
	if err != nil {
		rn.errs = append(rn.errs, err)
		return failed(rollup.ReasonApplyFailed, fmt.Sprintf("reading %s: %v", id, err))
	}
	if found && !metav1.IsControlledBy(existing, rn.t) {
		rn.configErr = true
		return failed(rollup.ReasonChildConflict, id+" exists and is not controlled by this Tenant")
	}
	// The webhook admits only valid parameters, so this catches a blueprint changed afterwards. We
	// leave an existing child as it is rather than pass the invalid value on.
	paramPath := field.NewPath("spec", "features").Key(name).Child("parameters")
	if errs := blueprint.CheckParameters(paramPath, bp, rn.t.Spec.Features[name].Parameters); len(errs) > 0 {
		rn.configErr = true
		rn.children[name] = found
		return failed(rollup.ReasonParameterInvalid, "parameters: "+errs.ToAggregate().Error())
	}

	desired := desiredChild(rn.t, name, gvk, spec)
	waiting := []string{tlmv1alpha1.TenantConditionNamespaceReady}
	if nsReady {
		waiting = rn.waitingFor(bp)
	}
	// Generated Secrets come before the child that reads them, and also reach a child that already
	// exists, so a cluster upgraded from an earlier milestone gets them without a spec change.
	if nsReady && (found || len(waiting) == 0) {
		if res, stop := rn.ensureSecrets(ctx, name); stop {
			rn.children[name] = found
			return res
		}
	}
	if len(waiting) > 0 {
		switch {
		case !found && !nsReady:
			return failed(rollup.ReasonDependenciesNotReady, "waiting for NamespaceReady")
		case !found:
			return failed(rollup.ReasonDependenciesNotReady, "waiting for: "+strings.Join(waiting, ", "))
		}
		rn.children[name] = true
		res := rn.evaluate(ctx, existing, bp)
		differs, err := rn.r.specDiffers(ctx, desired, existing)
		if err != nil {
			rn.errs = append(rn.errs, err)
		} else if differs {
			res.Message += "; spec update waiting for: " + strings.Join(waiting, ", ")
		}
		return res
	}

	if err := rn.r.patchChild(ctx, desired); err != nil {
		rn.errs = append(rn.errs, fmt.Errorf("applying %s: %w", id, err))
		if found {
			rn.children[name] = true
		}
		return failed(rollup.ReasonApplyFailed, fmt.Sprintf("applying %s: %v", id, err))
	}
	if !found {
		logf.FromContext(ctx).Info("created child", "blueprint", name, "kind", gvk.Kind)
	}
	rn.children[name] = true
	return rn.evaluate(ctx, desired, bp)
}

// staticChecks are the outcomes that need no API call, in the precedence of the design.
func (rn *run) staticChecks(name string) (readiness.Result, bool) {
	if err := rn.invalid[name]; err != nil {
		rn.configErr = true
		return failed(rollup.ReasonBlueprintInvalid, fmt.Sprintf("blueprint %s: %v", name, err)), true
	}
	if c, ok := rn.cycleOf[name]; ok {
		rn.configErr = true
		return failed(rollup.ReasonDependencyCycle, "dependsOn cycle: "+strings.Join(c, ", ")), true
	}
	for _, u := range rn.unmet {
		if u.Dependent == name {
			return failed(rollup.ReasonDependencyNotApplicable, fmt.Sprintf("depends on %s, which does not apply to this tenant", u.Dependency)), true
		}
	}
	return readiness.Result{}, false
}

// waitingFor lists the sorted dependencies that aren't ServiceReady both in this reconcile and in
// the stored status.
func (rn *run) waitingFor(bp *tlmv1alpha1.ServiceBlueprint) []string {
	var out []string
	for _, dep := range slices.Sorted(slices.Values(bp.Spec.DependsOn)) {
		if slices.Contains(out, dep) {
			continue
		}
		if rn.outcomes[dep].Ready {
			if meta.IsStatusConditionTrue(rn.t.Status.Conditions, tlmv1alpha1.ServiceReadyConditionType(dep)) {
				continue
			}
			rn.unpersisted = true
		}
		if _, inCycle := rn.cycleOf[dep]; inCycle {
			out = append(out, dep+" (in a dependsOn cycle)")
			continue
		}
		out = append(out, dep)
	}
	return out
}

func (rn *run) evaluate(ctx context.Context, child *unstructured.Unstructured, bp *tlmv1alpha1.ServiceBlueprint) readiness.Result {
	in, err := rn.r.observe(ctx, child, bp.Spec.Readiness.Condition)
	if err != nil {
		rn.errs = append(rn.errs, err)
		return failed(readiness.ReasonWorkloadsNotReady, fmt.Sprintf("%s %s: reading workloads: %v", child.GetKind(), child.GetName(), err))
	}
	return readiness.Evaluate(in)
}

func (rn *run) declaresIngress() bool {
	for _, name := range rn.applicable {
		if len(rn.catalog[name].Spec.Ingress) > 0 {
			return true
		}
	}
	return false
}

// routed lists the applicable blueprints with spec.ingress whose child CR we control, ready or not.
func (rn *run) routed() []ingress.RoutedService {
	var out []ingress.RoutedService
	for _, name := range rn.applicable {
		bp := rn.catalog[name]
		if len(bp.Spec.Ingress) > 0 && rn.children[name] {
			out = append(out, ingress.RoutedService{Blueprint: name, Paths: bp.Spec.Ingress})
		}
	}
	return out
}

// writeStatus patches the Tenant status only when it differs from the stored one. t was read live,
// and the patch carries its resourceVersion, so a newer write makes it fail and retry instead of
// being overwritten or compared against a stale copy.
func (r *Reconciler) writeStatus(ctx context.Context, t *tlmv1alpha1.Tenant, in rollup.Inputs, url string) error {
	old := t.DeepCopy()
	rollup.Apply(&t.Status, in, url)
	if equality.Semantic.DeepEqual(old.Status, t.Status) {
		return nil
	}
	if err := r.Status().Patch(ctx, t, client.MergeFromWithOptions(old, client.MergeFromWithOptimisticLock{}), client.FieldOwner(FieldOwner)); err != nil {
		return fmt.Errorf("writing Tenant status: %w", err)
	}
	ready := meta.FindStatusCondition(t.Status.Conditions, tlmv1alpha1.TenantConditionTenantReady)
	logf.FromContext(ctx).Info("status changed", "phase", t.Status.Phase, "ready", ready.Status, "reason", ready.Reason, "message", ready.Message)
	return nil
}

// logUnknownFeatures logs, once per Tenant generation, feature keys that name no blueprint. The
// webhook rejects them, but a Tenant admitted while no webhook ran, or before a blueprint was
// deleted, can still carry them.
func (r *Reconciler) logUnknownFeatures(ctx context.Context, t *tlmv1alpha1.Tenant, catalog map[string]*tlmv1alpha1.ServiceBlueprint) {
	var unknown []string
	for key := range t.Spec.Features {
		if _, ok := catalog[key]; !ok {
			unknown = append(unknown, key)
		}
	}
	if len(unknown) == 0 {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.unknownFeaturesLogged == nil {
		r.unknownFeaturesLogged = map[string]loggedGeneration{}
	}
	logged := loggedGeneration{uid: t.UID, generation: t.Generation}
	if r.unknownFeaturesLogged[t.Name] == logged {
		return
	}
	r.unknownFeaturesLogged[t.Name] = logged
	slices.Sort(unknown)
	logf.FromContext(ctx).Info("ignoring feature keys that match no blueprint", "keys", unknown)
}

// event records a normal Tenant event. The note must never hold a value from a Secret or spec.admin.
func (r *Reconciler) event(t *tlmv1alpha1.Tenant, reason, action, note string) {
	r.eventOf(t, corev1.EventTypeNormal, reason, action, note)
}

// eventOf records a Tenant event of eventType, with the same rule for the note as event.
func (r *Reconciler) eventOf(t *tlmv1alpha1.Tenant, eventType, reason, action, note string) {
	if r.Recorder != nil {
		r.Recorder.Eventf(t, nil, eventType, reason, action, "%s", note)
	}
}

type loggedGeneration struct {
	uid        types.UID
	generation int64
}

func (r *Reconciler) forgetUnknownFeatures(name string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.unknownFeaturesLogged, name)
}
