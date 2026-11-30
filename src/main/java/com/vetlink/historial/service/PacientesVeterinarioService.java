package com.vetlink.historial.service;

import com.vetlink.mascota.model.Mascota;
import com.vetlink.mascota.repository.MascotaRepository;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.util.List;
import java.util.function.Function;
import java.util.function.Supplier;
import java.util.regex.Pattern;

/**
 * Listados de mascotas con búsqueda opcional por la cédula (número de documento) del dueño actual:
 * <ul>
 *   <li>"Pacientes" del veterinario: mascotas que tienen o tuvieron alguna cita con él.</li>
 *   <li>"Mascotas" de recepción: mascotas con alguna cita en su veterinaria.</li>
 * </ul>
 * La búsqueda nunca amplía el alcance: solo filtra dentro del listado que ya podía ver cada rol.
 */
@Service
public class PacientesVeterinarioService {

    public static final int CEDULA_MIN = 5;
    public static final int CEDULA_MAX = 12;
    private static final Pattern SOLO_DIGITOS = Pattern.compile("\\d{" + CEDULA_MIN + "," + CEDULA_MAX + "}");
    /** Separadores que la gente suele escribir en una cédula ("1.012.345.678", "1012 345 678"). */
    private static final Pattern SEPARADORES = Pattern.compile("[\\s.\\-]");

    private final MascotaRepository mascotaRepository;

    public PacientesVeterinarioService(MascotaRepository mascotaRepository) {
        this.mascotaRepository = mascotaRepository;
    }

    /**
     * Resultado de la búsqueda.
     *
     * @param pacientes mascotas a mostrar
     * @param cedula    cédula normalizada que se buscó (null si no hubo búsqueda válida)
     * @param error     mensaje de validación para el usuario (null si la entrada es válida o vacía)
     */
    public record Resultado(List<Mascota> pacientes, String cedula, String error) {
        public boolean filtrado() {
            return cedula != null;
        }
    }

    /** Pacientes del veterinario (mascotas con alguna cita con él), filtrados por cédula si se indica. */
    @Transactional(readOnly = true)
    public Resultado buscar(Integer idVeterinario, String cedulaIngresada) {
        return buscar(cedulaIngresada,
                () -> mascotaRepository.buscarConCitaConVeterinario(idVeterinario),
                cedula -> mascotaRepository.buscarConCitaConVeterinarioPorDocumentoDuenio(idVeterinario, cedula));
    }

    /** Mascotas de la clínica (con alguna cita en ella) para recepción, filtradas por cédula si se indica. */
    @Transactional(readOnly = true)
    public Resultado buscarEnVeterinaria(Integer idVeterinaria, String cedulaIngresada) {
        return buscar(cedulaIngresada,
                () -> mascotaRepository.buscarConCitaEnVeterinaria(idVeterinaria),
                cedula -> mascotaRepository.buscarConCitaEnVeterinariaPorDocumentoDuenio(idVeterinaria, cedula));
    }

    /** Vacía: listado completo. Inválida: mensaje y listado completo. Válida: solo las del dueño. */
    private Resultado buscar(String cedulaIngresada, Supplier<List<Mascota>> todas,
                             Function<String, List<Mascota>> porCedula) {
        String texto = cedulaIngresada == null ? "" : cedulaIngresada.strip();
        if (texto.isEmpty()) {
            return new Resultado(todas.get(), null, null);
        }
        String cedula = normalizar(texto);
        if (cedula == null) {
            return new Resultado(todas.get(), null,
                    "La cédula debe tener solo números, entre " + CEDULA_MIN + " y " + CEDULA_MAX + " dígitos.");
        }
        return new Resultado(porCedula.apply(cedula), cedula, null);
    }

    /** Quita separadores comunes y devuelve la cédula si son solo dígitos con longitud válida; si no, null. */
    static String normalizar(String texto) {
        if (texto == null || texto.length() > 40) return null;
        String limpio = SEPARADORES.matcher(texto.strip()).replaceAll("");
        return SOLO_DIGITOS.matcher(limpio).matches() ? limpio : null;
    }
}
