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

package controller

import (
	"context"
	"fmt"
	"slices"

	appsv1 "k8s.io/api/apps/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
)

var (
	deploymentGK  = schema.GroupKind{Group: appsv1.GroupName, Kind: "Deployment"}
	statefulSetGK = schema.GroupKind{Group: appsv1.GroupName, Kind: "StatefulSet"}
)

// observe gathers the readiness inputs of one child: the Deployments and StatefulSets of its
// release, and its objects of a readinessKinds kind. An unreadable manifest gathers nothing;
// Evaluate reports it.
func (r *Reconciler) observe(ctx context.Context, child *unstructured.Unstructured, condition string) (readiness.Input, error) {
	in := readiness.Input{Child: child, ReadinessCondition: condition}
	manifest, _, _ := unstructured.NestedString(child.Object, "status", "deployedRelease", "manifest")
	if manifest == "" {
		return in, nil
	}
	refs, err := readiness.ReleaseObjects(manifest, child.GetNamespace())
	if err != nil {
		return in, nil
	}
	for _, ref := range refs {
		gv, err := schema.ParseGroupVersion(ref.APIVersion)
		if err != nil {
			continue
		}
		gk := schema.GroupKind{Group: gv.Group, Kind: ref.Kind}
		switch {
		case gk == deploymentGK:
			w, err := r.deployment(ctx, ref)
			if err != nil {
				return in, err
			}
			in.Workloads = append(in.Workloads, w)
		case gk == statefulSetGK:
			w, err := r.statefulSet(ctx, ref)
			if err != nil {
				return in, err
			}
			in.Workloads = append(in.Workloads, w)
		case slices.Contains(r.Config.ReadinessKinds, gk):
			o, err := r.conditionObject(ctx, gv.WithKind(ref.Kind), ref)
			if err != nil {
				return in, err
			}
			in.ConditionObjects = append(in.ConditionObjects, o)
		}
	}
	return in, nil
}

func (r *Reconciler) deployment(ctx context.Context, ref readiness.ObjectRef) (readiness.Workload, error) {
	w := readiness.Workload{Ref: ref}
	d := &appsv1.Deployment{}
	if found, err := r.getTyped(ctx, ref, d); err != nil || !found {
		return w, err
	}
	w.Found = true
	w.Generation, w.ObservedGeneration = d.Generation, d.Status.ObservedGeneration
	w.Desired = desiredReplicas(d.Spec.Replicas)
	w.Replicas, w.Ready, w.Updated = d.Status.Replicas, d.Status.ReadyReplicas, d.Status.UpdatedReplicas
	for _, c := range d.Status.Conditions {
		if c.Type == appsv1.DeploymentProgressing {
			w.ProgressingStatus, w.ProgressingReason = metav1.ConditionStatus(c.Status), c.Reason
		}
	}
	return w, nil
}

func (r *Reconciler) statefulSet(ctx context.Context, ref readiness.ObjectRef) (readiness.Workload, error) {
	w := readiness.Workload{Ref: ref}
	s := &appsv1.StatefulSet{}
	if found, err := r.getTyped(ctx, ref, s); err != nil || !found {
		return w, err
	}
	w.Found = true
	w.Generation, w.ObservedGeneration = s.Generation, s.Status.ObservedGeneration
	w.Desired = desiredReplicas(s.Spec.Replicas)
	w.Replicas, w.Ready, w.Updated = s.Status.Replicas, s.Status.ReadyReplicas, s.Status.UpdatedReplicas
	w.CurrentRevision, w.UpdateRevision = s.Status.CurrentRevision, s.Status.UpdateRevision
	return w, nil
}

func (r *Reconciler) getTyped(ctx context.Context, ref readiness.ObjectRef, obj client.Object) (bool, error) {
	switch err := r.Get(ctx, types.NamespacedName{Namespace: ref.Namespace, Name: ref.Name}, obj); {
	case apierrors.IsNotFound(err):
		return false, nil
	case err != nil:
		return false, fmt.Errorf("reading %s %s/%s: %w", ref.Kind, ref.Namespace, ref.Name, err)
	}
	return true, nil
}

func (r *Reconciler) conditionObject(ctx context.Context, gvk schema.GroupVersionKind, ref readiness.ObjectRef) (readiness.ConditionObject, error) {
	o := readiness.ConditionObject{Ref: ref}
	if err := r.watches.Ensure(gvk, roleNamespace, r.namespaceHandler()); err != nil {
		return o, err
	}
	u, found, err := r.getObject(ctx, gvk, ref.Namespace, ref.Name)
	if err != nil {
		return o, fmt.Errorf("reading %s %s/%s: %w", ref.Kind, ref.Namespace, ref.Name, err)
	}
	if found {
		o.Found = true
		o.Ready = readiness.ReadyCondition(u)
	}
	return o, nil
}

// desiredReplicas is spec.replicas, which the API server defaults to 1 when unset.
func desiredReplicas(r *int32) int32 {
	if r == nil {
		return 1
	}
	return *r
}
