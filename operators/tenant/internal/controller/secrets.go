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
	"crypto/rand"
	"encoding/base64"
	"fmt"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

const (
	// LabelGeneratedFor names the blueprint a generated Secret was created for.
	LabelGeneratedFor = "tlm.quantaspace.com/generated-for"

	// EventGeneratedSecretCreated is the Tenant event for a new generated Secret.
	EventGeneratedSecretCreated = "GeneratedSecretCreated"

	generatedSecretBytes = 32
)

// RandomValue returns 32 bytes from crypto/rand, base64url without padding: 43 characters.
func RandomValue() (string, error) {
	b := make([]byte, generatedSecretBytes)
	if _, err := rand.Read(b); err != nil {
		return "", fmt.Errorf("reading random bytes: %w", err)
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

// ensureSecrets creates the blueprint's generated Secrets before its child CR. It stops on the first
// Secret that another blueprint or another owner holds, or that it couldn't read or write.
func (rn *run) ensureSecrets(ctx context.Context, name string) (readiness.Result, bool) {
	for _, gs := range rn.catalog[name].Spec.GeneratedSecrets {
		if owner := rn.secretOwners[gs.Name]; owner != name {
			rn.configErr = true
			return failed(rollup.ReasonSecretConflict, fmt.Sprintf("generated Secret %s is also declared by blueprint %s", gs.Name, owner)), true
		}
		res, stop, err := rn.r.ensureSecret(ctx, rn.t, name, gs)
		if err != nil {
			rn.errs = append(rn.errs, err)
		} else if stop {
			rn.configErr = true
		}
		if stop {
			return res, true
		}
	}
	return readiness.Result{}, false
}

// ensureSecret creates the Secret if it's absent and adds its key if that's missing. It never changes
// a value that exists, so a reconcile never rotates the key. Reads go to the API server directly:
// the operator may not list or watch Secrets.
func (r *Reconciler) ensureSecret(ctx context.Context, t *tlmv1alpha1.Tenant, bp string, gs tlmv1alpha1.GeneratedSecret) (readiness.Result, bool, error) {
	ns := tenantNamespace(t.Name)
	id := ns + "/" + gs.Name
	// Two attempts: a Create that loses a race goes back to the Get once.
	for range 2 {
		existing := &corev1.Secret{}
		err := r.APIReader.Get(ctx, types.NamespacedName{Namespace: ns, Name: gs.Name}, existing)
		switch {
		case apierrors.IsNotFound(err):
			created, err := r.createSecret(ctx, t, bp, gs)
			if err != nil {
				return apiFailure(err)
			}
			if !created {
				continue
			}
			return readiness.Result{}, false, nil
		case err != nil:
			return apiFailure(fmt.Errorf("reading Secret %s: %w", id, err))
		case !metav1.IsControlledBy(existing, t):
			return failed(rollup.ReasonSecretConflict, fmt.Sprintf("Secret %s exists and is not controlled by this Tenant", id)), true, nil
		case len(existing.Data[gs.Key]) > 0:
			return readiness.Result{}, false, nil
		}
		if err := r.addSecretKey(ctx, existing, gs); err != nil {
			return apiFailure(err)
		}
		return readiness.Result{}, false, nil
	}
	return apiFailure(fmt.Errorf("creating Secret %s: it keeps appearing and disappearing", id))
}

// createSecret returns false, with no error, when the Secret appeared since our read.
func (r *Reconciler) createSecret(ctx context.Context, t *tlmv1alpha1.Tenant, bp string, gs tlmv1alpha1.GeneratedSecret) (bool, error) {
	value, err := RandomValue()
	if err != nil {
		return false, err
	}
	labels := tenantLabels(t.Name)
	labels[LabelGeneratedFor] = bp
	s := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name: gs.Name, Namespace: tenantNamespace(t.Name), Labels: labels,
			OwnerReferences: []metav1.OwnerReference{ownerRef(t)},
		},
		Type: corev1.SecretTypeOpaque,
		Data: map[string][]byte{gs.Key: []byte(value)},
	}
	switch err := r.Create(ctx, s, client.FieldOwner(FieldOwner)); {
	case apierrors.IsAlreadyExists(err):
		return false, nil
	case err != nil:
		return false, fmt.Errorf("creating Secret %s/%s: %w", s.Namespace, s.Name, err)
	}
	logf.FromContext(ctx).Info("created generated Secret", "blueprint", bp, "secret", gs.Name, "key", gs.Key)
	r.event(t, EventGeneratedSecretCreated, "Create",
		fmt.Sprintf("created Secret %s/%s with key %s for blueprint %s", s.Namespace, s.Name, gs.Key, bp))
	return true, nil
}

// addSecretKey patches only the missing key into a Secret we control.
func (r *Reconciler) addSecretKey(ctx context.Context, s *corev1.Secret, gs tlmv1alpha1.GeneratedSecret) error {
	value, err := RandomValue()
	if err != nil {
		return err
	}
	old := s.DeepCopy()
	if s.Data == nil {
		s.Data = map[string][]byte{}
	}
	s.Data[gs.Key] = []byte(value)
	if err := r.Patch(ctx, s, client.MergeFromWithOptions(old, client.MergeFromWithOptimisticLock{}), client.FieldOwner(FieldOwner)); err != nil {
		return fmt.Errorf("adding key %s to Secret %s/%s: %w", gs.Key, s.Namespace, s.Name, err)
	}
	logf.FromContext(ctx).Info("added the missing key to a generated Secret", "secret", gs.Name, "key", gs.Key)
	return nil
}

// apiFailure holds the child back with ApplyFailed and returns the error for the backoff.
func apiFailure(err error) (readiness.Result, bool, error) {
	return failed(rollup.ReasonApplyFailed, err.Error()), true, err
}
